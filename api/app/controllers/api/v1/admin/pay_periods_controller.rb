# frozen_string_literal: true

module Api
  module V1
    module Admin
      class PayPeriodsController < BaseController
        include Auditable
        include RecentVerification
        # `:corrective_paychecks` is the new off-cycle supplemental
        # endpoint — it mutates payroll state (creates a supplemental
        # period + a corrective payroll_item, mutates YTD), so it
        # belongs in the same AuditLog stream as commit/void/run_payroll.
        # Read-only previews (`:corrective_paycheck_preview`,
        # `:supplemental_pay_periods`) are deliberately omitted.
        rescue_from AdminOverrideService::AccessDenied do |error|
          render json: { error: error.message }, status: :forbidden
        end

        audit_actions :approve, :commit, :run_payroll, :record_client_approval,
                      :create_correction_run, :refresh_setup, :generate_fit_check,
                      :corrective_paychecks, :adopt_confirmed_workweek, :connect_corrected_hours,
                      :discard_worksheet_draft, :add_usual_pay
        before_action :set_pay_period, only: [
          :show, :review_wage_warning, :update, :destroy, :run_payroll, :adopt_confirmed_workweek, :approve, :unapprove, :commit,
          :promoted_payment_preview, :prepare_promoted_payment,
          :correct_pay_date, :void, :create_correction_run, :reopen_unpaid, :refresh_setup, :correction_preflight, :correction_history, :generate_fit_check, :complete_rollback_review,
          :corrective_paycheck_preview, :corrective_paychecks, :supplemental_pay_periods,
          :comparison, :payroll_field_inputs, :client_review, :record_client_approval, :override_client_approval, :corrected_hours, :connect_corrected_hours,
          :supplemental_withholding_method, :save_worksheet_draft, :discard_worksheet_draft, :discard_certified_hours, :add_usual_pay
        ]
        around_action :with_financial_pay_period_lock, only: [
          :review_wage_warning, :update, :destroy, :run_payroll, :refresh_setup, :generate_fit_check,
          :supplemental_withholding_method, :save_worksheet_draft, :discard_worksheet_draft, :add_usual_pay
        ]

        # GET /api/v1/admin/pay_periods
        def index
          @pay_periods = PayPeriod.where(company_id: current_company_id)
                                   .includes({ payroll_items: :legacy_disposition }, :voided_by, :correction_events, :company_workweek,
                                             :supplemental_pay_periods)
                                   .period_reverse_chronological

          # Filter by status
          @pay_periods = @pay_periods.where(status: params[:status]) if params[:status].present?

          # Filter by year
          @pay_periods = @pay_periods.for_year(params[:year].to_i) if params[:year].present?

          loaded = @pay_periods.to_a
          preload_pay_period_audit_logs!(loaded)
          preload_pay_period_pay_date_corrections!(loaded)
          preload_pay_period_created_users!(loaded)
          render json: {
            pay_periods: loaded.map { |pp| pay_period_json(pp, list: true) },
            meta: {
              total: loaded.size,
              statuses: PayPeriod.where(company_id: current_company_id).group(:status).count
            }
          }
        end

        # GET /api/v1/admin/pay_periods/:id
        def show
          PayrollReview::RevisionService.new(pay_period: @pay_period, actor: current_user).retry_publication_notification!
          render json: {
            pay_period: pay_period_json(@pay_period, include_items: true)
          }
        end

        def review_wage_warning
          reason = params[:reason].is_a?(String) ? params[:reason].strip : ""
          unless reason.present? && reason.length <= 1_000
            return render json: { error: "Enter a review reason of 1 to 1,000 characters." }, status: :unprocessable_entity
          end

          result = PayrollWageWarnings.record_review!(period: @pay_period, warning_key: params[:warning_key], reason: reason,
            user: current_user, audit_logs: pay_period_audit_logs(@pay_period))
          unless result
            return render json: { error: "This warning has changed. Reload payroll and review the current warning." }, status: :conflict
          end

          logs = result.is_a?(AuditLog) ? [ *pay_period_audit_logs(@pay_period), result ] : pay_period_audit_logs(@pay_period)
          render json: { wage_warnings: PayrollWageWarnings.new(@pay_period).warnings(audit_logs: logs) }
        end

        # PATCH /api/v1/admin/pay_periods/:id/supplemental_withholding_method
        # A bonus or commission run's own withholding method, before approval.
        # A blank method returns the run to the company setting.
        def supplemental_withholding_method
          SupplementalWithholdingOverrideService.new(pay_period: @pay_period, actor: current_user)
            .call(method: params[:supplemental_withholding_method], reason: params[:reason])
          render json: { pay_period: pay_period_json(@pay_period.reload) }
        rescue SupplementalWithholdingOverrideService::Error, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def corrected_hours
          service = TimeTracking::FinancialCorrectionService.new(pay_period: @pay_period, actor: current_user)
          render json: { corrected_hours: service.preview }
        rescue TimeTracking::FinancialCorrectionService::Error => e
          render json: { corrected_hours: { required: true, status: "needs_review", error: e.message, items: [] } }
        end

        def connect_corrected_hours
          service = TimeTracking::FinancialCorrectionService.new(pay_period: @pay_period, actor: current_user)
          render json: { corrected_hours: service.confirm!(expected_digest: params.require(:expected_digest)) }
        rescue TimeTracking::FinancialCorrectionService::Error, ActionController::ParameterMissing => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:id/adopt_confirmed_workweek
        #
        # Repairs the narrow ordering case where a draft was created
        # immediately before the employer confirmed the same legal workweek.
        # The service refuses imported source evidence and non-draft runs, and
        # only accepts an exact weekday/time/timezone match. Entered hours stay
        # in place; any prior calculation is invalidated and must be rerun.
        def adopt_confirmed_workweek
          PayPeriodConfirmedWorkweekAdoptionService.call!(pay_period: @pay_period, actor: current_user)
          render json: { pay_period: pay_period_json(@pay_period.reload, include_items: true) }
        rescue PayPeriodConfirmedWorkweekAdoptionService::AdoptionError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/pay_periods/:id/payroll_field_inputs
        # Returns the employee-specific payroll fields that are active and
        # effective for this pay date, including any saved per-period override.
        def payroll_field_inputs
          render json: {
            payroll_field_inputs: PayrollFieldInputBuilder.new(
              pay_period: @pay_period,
              company_id: current_company_id
            ).call.merge(named_loan_options: NamedPayrollLoanInput.options(@pay_period))
          }
        end

        def correction_preflight
          preview = PayrollRevisionPaymentPreflight.new(pay_period: @pay_period)
          reopen = preview.call(reopen: true)
          void = preview.call
          numbered = preview.employee_items.select { |item| item.check_number.present? }
          reviews = CheckNumberRelease.previews(numbered, pay_period: @pay_period, run_void: true)
          [ reopen, void ].each do |preflight|
            preflight[:employee_checks].each do |check|
              check[:number_release_review] = reviews[check[:id]] if reviews.key?(check[:id])
            end
          end
          render json: { correction_preflight: reopen, void_preflight: void,
            confirmation: AdminOverrideService.payroll_confirmation(@pay_period) }
        end

        def reopen_unpaid
          return unless rollback_verification_passed?

          correction = rollback_payroll!(reopen: true)
          render json: { source_pay_period: pay_period_json(@pay_period.reload),
            correction_run: pay_period_json(correction, include_items: true) }, status: :created
        rescue ArgumentError, PayPeriodCorrectionService::CorrectionError, PayrollLiabilityPostingService::Error, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # Refresh setup under the shared company/period lock without expanding
        # the roster or overwriting entered wages. Reapproval is required.
        def refresh_setup
          unless @pay_period.can_edit? && %w[draft calculated approved].include?(@pay_period.status)
            raise ArgumentError, "Only draft, calculated, or approved payroll can refresh setup"
          end
          @worksheet_drafts.ensure_no_pending!("Refresh setup")
          scope_attributes = refresh_scope_attributes
          ids = @pay_period.payroll_items.pluck(:employee_id)
          return unless ids.empty? || source_coverage_acknowledged?

          @worksheet_drafts.guard_pending!("Refresh setup")
          @refreshing_setup = true
          @pay_period.invalidate_calculation!(reason: "Employee/client setup refreshed; previous approval is no longer valid")
          @pay_period.update!(scope_attributes)
          if ids.empty?
            render json: { pay_period: pay_period_json(@pay_period, include_items: true), results: { success: [], skipped: [], errors: [] } }
          else
            @preserve_entered_pay_rates = true
            %i[hours salary_overrides bonuses tips tips_paid_out service_charge_wages loan_deductions
              named_loan_payments custom_earnings custom_deductions payroll_adjustments payroll_field_inputs].each { |key| params.delete(key) }
            params[:employee_ids] = ids
            run_payroll
          end
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:id/add_usual_pay
        # "Add their usual pay" for salaried people missing from this run: the
        # standard calculation, for everyone already in it plus them, at their
        # pay on the period's end date. Only people the expected entries offer
        # it to (fixed salary, not in the run, nothing blocking their setup, on
        # a run that pays base salary); anyone else needs Enter pay.
        def add_usual_pay
          requested = Array(params[:employee_ids]).map { |value| strict_employee_id(value) }
          if requested.empty? || requested.any?(&:nil?) || requested.uniq.size != requested.size
            return render json: { error: "Choose who to add." }, status: :unprocessable_entity
          end
          offered = PayrollExpectedEntries.new(@pay_period).usual_pay_employee_ids
          refused = requested - offered
          # A second tab or a double click: they were just added.
          already = @pay_period.payroll_items.where(employee_id: refused).includes(:employee).map(&:employee).compact
          if already.any?
            names = already.sort_by { |employee| [ employee.last_name.to_s, employee.first_name.to_s ] }.map(&:full_name)
            return render json: { error: "#{names.to_sentence} #{names.one? ? 'is' : 'are'} already in this payroll. Reload to see their pay.",
              code: "usual_pay_already_added", employee_ids: already.map(&:id) }, status: :unprocessable_entity
          end
          if refused.any?
            names = Employee.where(company_id: @pay_period.company_id, id: refused).order(:last_name, :first_name).map(&:full_name)
            return render json: { error: "Usual pay can't be added for #{names.presence&.to_sentence || 'this person'}. Use Enter pay instead.",
              code: "usual_pay_unavailable", employee_ids: refused }, status: :unprocessable_entity
          end
          # Refused before guard_pending!, so a refused request leaves the
          # worksheet revision as it was.
          if @pay_period.pending_portal_submission?
            return render json: { error: "Review the pending portal revision: import it or record a source disposition before calculating payroll." }, status: :unprocessable_entity
          end
          @worksheet_drafts.ensure_no_pending!("Adding usual pay")
          existing_items = @pay_period.payroll_items.preload(employee: :employee_compensation_changes).to_a
          # Kept rows keep their rate, but the calculation reads the pay type,
          # salary type, pay frequency and contractor pay type as of the
          # period's last day, so any of them changing since the row was
          # worked out would reprice it. Staff recalculate that themselves.
          if (changed = existing_items.find { |item| usual_pay_basis_changed?(item) })
            name = changed.employee&.full_name || "Someone in this payroll"
            # Hours brought in since the last calculation: nothing changed, the
            # row just hasn't been worked out yet.
            reason, code = if usual_pay_basis_saved?(changed)
              [ "#{name}'s pay type changed.", "usual_pay_pay_type_changed" ]
            else
              [ "#{name}'s pay hasn't been worked out yet.", "usual_pay_not_calculated" ]
            end
            return render json: { error: "#{reason} Recalculate this payroll first, then add usual pay.", code: code },
              status: :unprocessable_entity
          end
          existing = existing_items.map(&:employee_id)
          return unless source_coverage_acknowledged?

          @worksheet_drafts.guard_pending!("Adding usual pay")
          @adding_usual_pay = requested
          # Everyone already in the run keeps the rate saved on their row, as
          # refresh_setup does: a pending pay change keeps its "recalculate"
          # notice for staff to apply on purpose.
          @preserve_rates_for_employee_ids = existing.to_set
          # The same request a worksheet calculation makes, with no new inputs:
          # saved hours and amounts stay as they are.
          %i[hours salary_overrides bonuses tips tips_paid_out service_charge_wages loan_deductions
            named_loan_payments custom_earnings custom_deductions payroll_adjustments payroll_field_inputs].each { |key| params.delete(key) }
          params[:employee_ids] = (existing + requested).uniq
          run_payroll
        end

        # POST /api/v1/admin/pay_periods
        def create
          attrs = pay_period_params.to_h
          starting_check_number = attrs.delete("starting_check_number")
          intent_was_submitted = attrs["run_purpose"].present? || attrs.key?("includes_base_salary") || attrs.key?("includes_recurring_items")
          attrs["run_purpose"] ||= "regular"
          attrs["run_purpose_source"] = "operator_selected" if intent_was_submitted
          attrs["includes_base_salary"] = attrs["run_purpose"] == "regular" unless attrs.key?("includes_base_salary")
          attrs["includes_recurring_items"] = attrs["run_purpose"] == "regular" unless attrs.key?("includes_recurring_items")
          gate = PayrollGoLiveGate.new(company: current_company, pay_date: attrs["pay_date"])
          if gate.comparison_only? && starting_check_number.present?
            raise ArgumentError, "Starting check number is not used for comparison runs"
          end
          attrs["parallel_run"] = true if gate.comparison_only?
          @pay_period = PayPeriod.new(attrs)
          @pay_period.company_id = current_company_id
          @pay_period.status = "draft"

          ActiveRecord::Base.transaction do
            locked_company = Company.lock.find(current_company_id)
            if starting_check_number.present?
              apply_starting_check_number!(starting_check_number, company: locked_company)
            end
            payday_guard = PaydayRule::PayPeriodGuard.prepare!(@pay_period, confirmed: params[:confirm_pay_date])
            @pay_period.save!
            payday_guard.record_confirmation!(actor: current_user)
          end

          if @pay_period.persisted?
            render json: { pay_period: pay_period_json(@pay_period),
              unconfirmed_contact_changes: EmployeeContactChangeToConfirm.unconfirmed_count(current_company) }, status: :created
          end
        rescue PaydayRule::PayPeriodGuard::ConfirmationRequired => e
          render json: { error: e.message, errors: [ e.message ], payday_decision: e.decision.as_json }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          errors = e.record&.errors&.full_messages.presence || [ e.message ]
          Rails.logger.warn("[PayPeriods#create] Rejected for company=#{current_company_id} user=#{current_user_id}: #{errors.join('; ')}")
          render json: { errors: errors }, status: :unprocessable_entity
        rescue ArgumentError => e
          Rails.logger.warn("[PayPeriods#create] Rejected for company=#{current_company_id} user=#{current_user_id}: #{e.message}")
          render json: { error: e.message, errors: [ e.message ] }, status: :unprocessable_entity
        end

        # PATCH/PUT /api/v1/admin/pay_periods/:id
        def update
          @pay_period_audit_before_values = AuditRecordSnapshot.values_for(@pay_period)

          unless @pay_period.can_edit?
            message = if @pay_period.voided?
              "Cannot edit a voided pay period"
            elsif @pay_period.training_baseline?
              "Copied payroll history is locked reference evidence"
            else
              "Cannot edit a committed pay period"
            end
            return render json: { error: message }, status: :unprocessable_entity
          end

          start_date_was = @pay_period.start_date
          end_date_was = @pay_period.end_date
          pay_date_was = @pay_period.pay_date
          was_draft = @pay_period.draft?

          if !@pay_period.draft? && purpose_fields_submitted?
            return render json: { error: "Run purpose, base salary, and recurring employee setup can only change while the pay period is a draft" }, status: :unprocessable_entity
          end

          begin
            @pay_period.transaction(requires_new: true) do
              update_attributes = pay_period_params.to_h
              if purpose_fields_submitted?
                update_attributes["run_purpose_source"] = "operator_selected"
              end
              if update_attributes["run_purpose"].present?
                update_attributes["includes_base_salary"] = update_attributes["run_purpose"] == "regular" unless update_attributes.key?("includes_base_salary")
                update_attributes["includes_recurring_items"] = update_attributes["run_purpose"] == "regular" unless update_attributes.key?("includes_recurring_items")
              end
              @pay_period.assign_attributes(update_attributes)
              payday_guard = PaydayRule::PayPeriodGuard.prepare!(@pay_period, confirmed: params[:confirm_pay_date])
              @pay_period.save!
              payday_guard.record_confirmation!(actor: current_user)
              dates_changed = start_date_was != @pay_period.start_date || end_date_was != @pay_period.end_date || pay_date_was != @pay_period.pay_date
              refuse_stranded_certified_hours! if start_date_was != @pay_period.start_date || end_date_was != @pay_period.end_date

              inputs_changed = @pay_period.previous_changes.keys.intersect?(PayrollReview::CalculationSnapshot::PAY_PERIOD_FIELDS)
              if !was_draft && (dates_changed || inputs_changed)
                @pay_period.invalidate_calculation!(reason: "Pay period details changed after calculation.")
              end
            end

            render json: { pay_period: pay_period_json(@pay_period) }
          rescue PaydayRule::PayPeriodGuard::ConfirmationRequired => e
            render json: { error: e.message, errors: [ e.message ], payday_decision: e.decision.as_json }, status: :unprocessable_entity
          rescue ActiveRecord::RecordInvalid
            render json: { errors: @pay_period.errors.full_messages }, status: :unprocessable_entity
          rescue ::CertifiedPayroll::CalculationError => e
            render json: { error: e.message, errors: [ e.message ] }, status: :unprocessable_entity
          end
        end

        # POST /api/v1/admin/pay_periods/:id/discard_certified_hours
        # Removes the named workers' certified hours from a draft or calculated
        # run, with the certified switch on or off, so the run can be paid
        # ordinarily or deleted (docs/certified-payroll/CALCULATION_DESIGN.md
        # §1.4 step 8). Paychecks stay; a certified paycheck still needs Reset.
        def discard_certified_hours
          employee_ids = requested_employee_ids
          unless employee_ids
            return render json: { error: "Choose the workers whose certified hours to remove, each once." }, status: :unprocessable_entity
          end

          removed = ::CertifiedPayroll::TimeEntries.discard!(pay_period: @pay_period, employee_ids: employee_ids, actor: current_user,
            reason: params[:reason])
          render json: { removed: removed, pay_period: pay_period_json(@pay_period.reload) }
        rescue ::CertifiedPayroll::Setup::Invalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # DELETE /api/v1/admin/pay_periods/:id
        def destroy
          if @pay_period.correction_run?
            unless @pay_period.draft?
              return render json: { error: "Can only delete draft correction run pay periods" }, status: :unprocessable_entity
            end

            # CPR-73: accept an operator-supplied reason for audit clarity
            deletion_reason = params[:reason].to_s.strip
            if deletion_reason.blank?
              deletion_reason = "Draft correction run deleted by operator"
            end

            begin
              if @pay_period.source_pay_period_id.blank?
                return render json: { error: "Cannot delete orphaned correction run without source linkage" }, status: :unprocessable_entity
              end
              @worksheet_drafts.before_delete!(worksheet_expectation)

              deleted_run_id = @pay_period.id
              source_period  = nil
              source_period_id = nil
              correction_event = nil

              ActiveRecord::Base.transaction(requires_new: true) do
                # Company first, as every payroll change takes it; the audit
                # event below references the company.
                Company.lock.find(@pay_period.company_id)
                locked_run = PayPeriod.lock("FOR UPDATE").find(@pay_period.id)
                unless locked_run.draft? && locked_run.correction_run?
                  locked_run.errors.add(:base, "Can only delete draft correction run pay periods")
                  raise ActiveRecord::RecordInvalid.new(locked_run)
                end

                source = PayPeriod.lock("FOR UPDATE").find(locked_run.source_pay_period_id)

                if locked_run.correction_events.exists?
                  locked_run.errors.add(:base, "Cannot delete correction run: audit events are attached to this run")
                  raise ActiveRecord::RecordInvalid.new(locked_run)
                end

                locked_run.ensure_deletable!

                source.update!(superseded_by_id: nil) if source.superseded_by_id == locked_run.id

                correction_event = PayPeriodCorrectionEvent.record!(
                  action_type: "correction_run_deleted",
                  pay_period: source,
                  resulting_pay_period: nil,
                  actor: current_user,
                  reason: deletion_reason,
                  extra_metadata: {
                    deleted_correction_run_id: locked_run.id
                  }
                )

                locked_run.destroy!
                source_period_id = source.id
              end

              source_period = PayPeriod.includes(:payroll_items, :voided_by, :source_pay_period, :correction_events)
                                     .find(source_period_id)

              begin
                AuditLog.record!(
                  user:        current_user,
                  company_id:  current_company_id,
                  action:      "delete_draft_correction_run",
                  record_type: "PayPeriod",
                  record_id:   deleted_run_id,
                  metadata:    { reason: deletion_reason, source_pay_period_id: source_period.id },
                  ip_address:  request.remote_ip,
                  user_agent:  request.user_agent
                )
                skip_default_audit_log!
              rescue StandardError => e
                Rails.logger.error("[CPR-73] AuditLog delete_draft_correction_run failed for pay_period=#{deleted_run_id}: #{e.class}: #{e.message}")
                AuditLogFailure.report(e, doing: "Writing an activity log entry", action: "delete_draft_correction_run")
              end

              return render json: {
                source_pay_period:         pay_period_json(source_period),
                deleted_correction_run_id: deleted_run_id,
                correction_event:          correction_event_json(correction_event)
              }, status: :ok
            rescue ActiveRecord::RecordInvalid => e
              return render json: { error: e.record.errors.full_messages.join(", ") }, status: :unprocessable_entity
            rescue ActiveRecord::RecordNotFound
              return render json: { error: "Source pay period not found" }, status: :unprocessable_entity
            rescue ActiveRecord::InvalidForeignKey, ActiveRecord::DeleteRestrictionError => e
              return render json: { error: e.message }, status: :unprocessable_entity
            end
          end

          if @pay_period.committed?
            return render json: { error: "Cannot delete a committed pay period" }, status: :unprocessable_entity
          end

          @worksheet_drafts.before_delete!(worksheet_expectation)
          # The action rescues below, inside the financial-lock transaction. A
          # savepoint must roll back child deletes before that rescue renders 422.
          @pay_period.with_lock(requires_new: true) do
            @pay_period.ensure_deletable!
            PayrollImportRecord.where(pay_period_id: @pay_period.id).delete_all
            # A "next pay period not ready" reminder is keyed by its cycle
            # dates, so it keeps its delivery history without the draft.
            PayrollReminderLog.where(pay_period_id: @pay_period.id, reminder_type: PayrollReminderService::PAY_PERIOD_NOT_READY_TYPE)
              .update_all(pay_period_id: nil, updated_at: Time.current)
            @pay_period.destroy!
          end
          head :no_content
        rescue ActiveRecord::RecordNotDestroyed => e
          reason = e.record.errors.full_messages.to_sentence.presence || "This run has linked payroll records that must be kept."
          render json: { error: "Could not delete payroll run. #{reason}" }, status: :unprocessable_entity
        rescue ActiveRecord::InvalidForeignKey, ActiveRecord::DeleteRestrictionError
          render json: { error: "This payroll run is linked to retained payroll or payment evidence and cannot be deleted. Keep the run for its payroll history." }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:id/run_payroll
        # Run payroll calculations for all employees in this pay period
        def run_payroll
          if @pay_period.pending_portal_submission?
            return render json: { error: "Review the pending portal revision: import it or record a source disposition before calculating payroll." }, status: :unprocessable_entity
          end
          unless @pay_period.draft? || @pay_period.calculated?
            return render json: { error: "Can only run payroll on draft or calculated pay periods" }, status: :unprocessable_entity
          end
          # refresh_setup already refused pending draft edits and passes no worksheet.
          @worksheet_drafts.before_calculate!(worksheet_expectation) unless @refreshing_setup || @adding_usual_pay
          return unless source_coverage_acknowledged?

          if params.key?(:named_loan_payments) && !params[:named_loan_payments].respond_to?(:to_unsafe_h)
            return render json: { error: "Named loan inputs must be an object keyed by employee" }, status: :unprocessable_entity
          end

          PayrollGoLiveGate.new(company: @pay_period.company, pay_date: @pay_period.pay_date)
            .require_live_payroll!(parallel_run: @pay_period.parallel_run?)

          # Explicit selections remain authoritative. The worksheet receives the
          # same initial defaults below, including salary after hourly imports.
          # Recalculations and special runs retain their selected roster.
          submitted_employee_ids = submitted_payroll_employee_ids
          excluded_employee_ids = @pay_period.pay_period_excluded_employees.pluck(:employee_id)
          if params.key?(:employee_ids) && Array(params[:employee_ids]).empty?
            return render json: { error: "Select at least one employee before calculating payroll" }, status: :unprocessable_entity
          end
          employee_ids = if params.key?(:employee_ids)
            Array(params[:employee_ids])
          else
            PayPeriodDefaultRoster.new(@pay_period).employee_ids(additional_employee_ids: submitted_employee_ids)
          end
          employee_ids = employee_ids.map(&:to_i).uniq - excluded_employee_ids

          results = { success: [], skipped: [], errors: [] }

          eligible_scope = Employee.where(id: employee_ids, company_id: current_company_id)
            .eligible_for_payroll_run(@pay_period, explicitly_selected: params[:employee_ids].present?)
          employees_by_id = eligible_scope
                                     .includes(:company, :employee_deductions, :deduction_types, :employee_loans, :employee_w4_elections, :employee_withholding_letters, :employee_wage_rates, :employee_ytd_totals, employee_payroll_fields: :payroll_field_definition)
                                     .preload(:employee_compensation_changes, :employee_wage_rate_versions)
                                     .index_by(&:id)

          history_errors = preload_ytd_caches!(employees_by_id.values, @pay_period)
          annual_fica_contexts = EmployeeYearFicaContext.batch(company: current_company, employees: employees_by_id.values,
            year: @pay_period.pay_date.year, excluding_pay_period_id: @pay_period.id)
          payroll_field_input_applier = PayrollFieldInputApplier.new(
            pay_period: @pay_period,
            company_id: current_company_id
          )

          input_snapshots = payroll_input_snapshots
          @payroll_input_changes = []

          CompanyFeatures.with_cache do
            client_managed_lifecycle = CompanyFeatures.for(@pay_period.company).client_managed_employee_lifecycle?

            employee_ids.each do |employee_id|
            employee = employees_by_id[employee_id.to_i]
            unless employee
              # A saved paycheck for someone no longer eligible, or wages entered
              # for someone explicitly chosen, would otherwise be dropped silently
              # from a "successful" calculation.
              stale = @pay_period.payroll_items.find_by(employee_id: employee_id.to_i)&.employee
              stale ||= Employee.find_by(id: employee_id.to_i, company_id: current_company_id) if params.key?(:employee_ids)
              if stale
                readiness_blocker = PayrollReadinessPolicy.readiness_blocker_for(
                  pay_period: @pay_period,
                  employee: stale,
                  payroll_item: @pay_period.payroll_items.find_by(employee_id: stale.id)
                )
                error_message = if readiness_blocker
                  "#{stale.full_name} — #{readiness_blocker.reason}"
                else
                  "#{stale.full_name} is no longer eligible for this run (status or new-hire paperwork). Resolve it, or remove them from payroll, then calculate again."
                end
                results[:errors] << { employee_id: stale.id, name: stale.full_name, error: error_message }
              end
              next
            end
            if history_errors[employee.id]
              results[:errors] << { employee_id: employee.id, name: employee.full_name, error: history_errors[employee.id] }
              next
            end

            begin
              # "500abc" would pay nothing here and 500.00 elsewhere: refuse it.
              if (amount_problem = PayrollAmountText.first_message(
                  PayrollAmountText::PAYCHECK_LISTS.to_h { |list| [ list, params.dig(list, employee.id.to_s) ] }.compact,
                  PayrollAmountText::PAYCHECK_LISTS, person: employee.full_name))
                raise ArgumentError, amount_problem
              end
              # Find or create payroll item for this employee
              payroll_item = @pay_period.payroll_items.find_or_initialize_by(employee_id: employee.id)
              payroll_item.employee = employee
              PayrollCorrectionPayBasisGuard.validate!(payroll_item)
              pay_basis_changed = payroll_item.persisted? && payroll_item.employment_type != employee.payroll_compensation_on(@pay_period.end_date).employment_type
              # Draft/calculated rows must reflect the employee classification used by
              # the calculator. Otherwise a contractor-to-W-2 change can calculate
              # FICA while retaining a contractor snapshot that reporting excludes.
              payroll_item.employment_type = employee.payroll_compensation_on(@pay_period.end_date).employment_type

              # Set defaults from employee if new record
              if payroll_item.new_record?
                payroll_item.company_id = current_company_id
                payroll_item.hours_worked = 0
              end
              scoped = PayrollReadinessPolicy.fingerprint_scoped?(
                employee: employee,
                pay_period: @pay_period,
                client_managed: client_managed_lifecycle
              )
              payroll_item.sync_payment_delivery_method_for_calculation!(
                pay_period: @pay_period,
                employee: employee,
                client_managed: client_managed_lifecycle
              )

              preserve_correction_rate = if @pay_period.correction_run?
                if scoped
                  PayrollReadinessPolicy.verified_correction_paycheck?(
                    pay_period: @pay_period,
                    employee: employee,
                    payroll_item: payroll_item
                  )
                else
                  true
                end
              else
                false
              end
              sync_pay_rate_from_employee(payroll_item, employee) unless preserve_entered_rates?(employee) || preserve_correction_rate
              if pay_basis_changed && !@pay_period.correction_run? && payroll_item.timekeeping_source != "correction_reference"
                payroll_item.pay_rate = employee.default_payroll_rate_on(@pay_period.end_date)
              end
              payroll_item.sync_default_custom_earnings!(employee)
              payroll_item.sync_default_payroll_adjustments!(employee)

              # Use hours from params if provided
              manual_change = false
              if params[:hours] && params[:hours][employee_id.to_s]
                hours_data = params[:hours][employee_id.to_s]
                wage_rate_hours = hours_data[:wage_rates] || hours_data["wage_rates"]
                # "400 hours" would be 0 to the limit and 400 to the calculator: refuse it.
                if (text_problem = PayrollHoursLimit.not_a_number_message(hours_data))
                  raise ArgumentError, text_problem
                end
                # Leave on a Payroll time paycheck priced by rate bucket must
                # agree with the buckets, checked as the worksheet row does.
                requested_leave = { "holiday_hours" => :holiday, "pto_hours" => :pto }
                  .select { |_field, key| hours_data.key?(key) }.transform_values { |key| hours_data[key] }
                changed_leave = requested_leave.select { |field, value| value.to_d != payroll_item[field].to_d }.keys
                if (leave_problem = PayrollWageRateInput.scalar_leave_edit_problem(payroll_item, changed_leave,
                    allocations: wage_rate_hours, requested: requested_leave))
                  raise ArgumentError, leave_problem
                end

                manual_change = HoursSources::Write.manual_change?(payroll_item, regular: hours_data[:regular],
                  overtime: hours_data[:overtime], allocations: wage_rate_hours)
                unless payroll_item.correction_entry?
                  # Hours no paycheck could hold are refused before anyone is asked which hours to use.
                  refuse_too_many_hours!(payroll_item, hours_data, wage_rate_hours)
                  # High hours above what the paycheck has need the person's confirmation of
                  # exactly these hours, whichever box changed (holiday hours too, which
                  # manual_change does not count). Hours no higher than saved never ask.
                  refuse_unconfirmed_high_hours!(payroll_item, hours_data, wage_rate_hours,
                    params.dig(:high_hours_confirmations, employee_id.to_s))
                end
                use_manual_hours = !manual_change || hours_source_write.accept?(payroll_item, source: "manual",
                  incoming: HoursSources::Write.incoming_hours(payroll_item, regular: hours_data[:regular],
                    overtime: hours_data[:overtime], allocations: wage_rate_hours))
                if use_manual_hours && wage_rate_hours.present?
                  apply_wage_rate_hours(payroll_item, wage_rate_hours, employee)
                elsif use_manual_hours && Timekeeping::NativeExactPay.requires_buckets?(payroll_item)
                  # Payroll time priced these hours by rate bucket. As on the
                  # worksheet row, sending no buckets keeps them, and new
                  # scalar hours can't replace them.
                  raise ArgumentError, Timekeeping::NativeExactPay::CHANGED if manual_change
                elsif use_manual_hours
                  payroll_item.clear_wage_rate_hours!
                  sync_pay_rate_from_employee(payroll_item, employee) unless preserve_entered_rates?(employee) || preserve_correction_rate
                  payroll_item.hours_worked = hours_data[:regular] if hours_data[:regular]
                  payroll_item.overtime_hours = hours_data[:overtime] if hours_data[:overtime]
                  payroll_item.holiday_hours = hours_data[:holiday] if hours_data[:holiday]
                  payroll_item.pto_hours = hours_data[:pto] if hours_data[:pto]
                end
              end

              # Reject altered frozen inputs before field/loan draft writes can
              # persist; the calculator and finalization recheck independently.
              TimeTracking::SourceEarningsConservation.validate!(payroll_item, employee: employee)

              # Apply salary override for variable-salary employees
              if params[:salary_overrides] && params[:salary_overrides][employee_id.to_s]
                override_val = BigDecimal(params[:salary_overrides][employee_id.to_s].to_s)
                next_override = override_val.positive? ? override_val : nil
                if payroll_item.salary_override.to_d != next_override.to_d
                  payroll_item.clear_imported_period_pay_evidence!
                end
                payroll_item.salary_override = next_override
              end

              # An omitted bonus preserves this paycheck; explicit zero clears it.
              if params[:bonuses]&.key?(employee_id.to_s)
                PayrollBonusInput.manual!(payroll_item, params[:bonuses][employee_id.to_s])
              end

              # Apply tips from the Adjust Hours table
              if params[:tips] && params[:tips][employee_id.to_s]
                tip_data = params[:tips][employee_id.to_s]
                tip_amount = (tip_data[:amount] || tip_data["amount"]).to_f
                tip_pool = (tip_data[:pool] || tip_data["pool"]).to_s.presence
                payroll_item.reported_tips = tip_amount > 0 ? tip_amount : 0
                payroll_item.tip_pool = tip_pool
              end

              if params[:tips_paid_out] && params[:tips_paid_out][employee_id.to_s]
                tips_paid_out_val = params[:tips_paid_out][employee_id.to_s].to_f
                payroll_item.tips_paid_out = tips_paid_out_val > 0 ? tips_paid_out_val : 0
              end

              if params[:service_charge_wages] && params[:service_charge_wages][employee_id.to_s]
                service_charge_val = params[:service_charge_wages][employee_id.to_s].to_f
                payroll_item.service_charge_wages = service_charge_val > 0 ? service_charge_val : 0
              end

              if params[:named_loan_payments]&.key?(employee_id.to_s)
                NamedPayrollLoanInput.apply!(payroll_item: payroll_item, inputs: params[:named_loan_payments][employee_id.to_s])
              end

              # Apply loan deductions from the Adjust Hours table
              if params[:loan_deductions] && params[:loan_deductions][employee_id.to_s]
                loan_val = params[:loan_deductions][employee_id.to_s].to_f
                payroll_item.loan_deduction = loan_val > 0 ? loan_val : 0
              end

              if params[:custom_earnings] && params[:custom_earnings][employee_id.to_s]
                payroll_item.custom_earnings = PayrollItem.normalize_custom_earning_entries(params[:custom_earnings][employee_id.to_s])
                payroll_item.mark_custom_earnings_overridden!
              end

              if params[:custom_deductions] && params[:custom_deductions][employee_id.to_s]
                payroll_item.custom_deductions = PayrollItem.normalize_custom_deduction_entries(params[:custom_deductions][employee_id.to_s])
              end

              if params[:payroll_adjustments] && params[:payroll_adjustments][employee_id.to_s]
                payroll_item.payroll_adjustments = PayrollItem.normalize_payroll_adjustments(params[:payroll_adjustments][employee_id.to_s])
                payroll_item.mark_payroll_adjustments_overridden!
              end

              if params[:payroll_field_inputs] && params[:payroll_field_inputs][employee_id.to_s]
                payroll_field_input_applier.apply!(
                  payroll_item: payroll_item,
                  employee: employee,
                  inputs: params[:payroll_field_inputs][employee_id.to_s]
                )
              end

              if payroll_item.variable_salary_missing?
                if payroll_item.new_record? && PayrollItemActivity.classify(payroll_item) == :verified_empty &&
                   !Array(params[:employee_ids]).map(&:to_i).include?(employee.id)
                  # The unsaved child is in the association target; a later
                  # pay-period update would otherwise autosave it.
                  @pay_period.association(:payroll_items).target.delete(payroll_item)
                  results[:skipped] << { employee_id: employee.id, name: employee.full_name, reason: "No payroll activity" }
                  next
                end
                results[:errors] << {
                  employee_id: employee.id,
                  name: employee.full_name,
                  error: "Enter this employee's variable salary amount for the pay period before recalculating."
                }
                next
              end

              # Calculate payroll
              PayrollItem.transaction(requires_new: true) do
                unless preserve_entered_rates?(employee) || payroll_item.timekeeping_source == "correction_reference"
                  PayrollWageRateInput.prepare_for_recalculation!(payroll_item, @pay_period)
                  PayrollTimeAllocationService.call!(payroll_item: payroll_item, hours_write: hours_source_write,
                    prefer_saved_hours: manual_change)
                end
                payroll_item.calculate!(
                  annual_fica_context: annual_fica_contexts.fetch(employee.id),
                  preserve_entered_pay_rates: preserve_entered_rates?(employee) || preserve_correction_rate
                )
                case PayrollItemActivity.classify(payroll_item)
                when :verified_empty
                  # The worksheet includes the active roster, but an employee
                  # with no payroll activity is not part of this pay period.
                  payroll_item.destroy!
                  # Clearing someone's hours (8 → 0) is still a staff entry.
                  track_payroll_input_change(payroll_item, employee, input_snapshots[employee.id])
                  results[:skipped] << { employee_id: employee.id, name: employee.full_name, reason: "No payroll activity" }
                when :review
                  raise ArgumentError, "#{employee.full_name} has a zero-pay payroll item with source or payment evidence. Review or remove it before finalizing this run."
                else
                  results[:success] << { employee_id: employee.id, name: employee.full_name }
                  track_payroll_input_change(payroll_item, employee, input_snapshots[employee.id])
                end
              end
            rescue HoursSources::Write::Conflict
              raise
            rescue *PayrollCalculationHistory::ERRORS => e
              results[:errors] << { employee_id: employee.id, name: employee.full_name, error: PayrollCalculationHistory.message(e) }
            rescue StandardError => e
              results[:errors] << { employee_id: employee.id, name: employee.full_name, error: e.message }
            end
            end
          end

          # Update pay period status
          if results[:errors].empty?
            calculation_attributes = {
              status: "calculated",
              calculated_at: Time.current,
              calculated_by_id: current_user_id,
              approved_at: nil,
              approved_by_id: nil
            }
            if @pay_period.intake_stale_session&.status == "applied"
              calculation_attributes.merge!(
                intake_stale_at: nil,
                intake_stale_reason: nil,
                intake_stale_session: nil
              )
            end
            @pay_period.update!(calculation_attributes)
            @payroll_review_package = PayrollReview::RevisionService.new(pay_period: @pay_period, actor: current_user).issue!
            @pay_period.invalidate_later_rehearsal_calculations!
          else
            # A failed attempt must not retain approval eligibility from an
            # earlier calculation. Discard unsaved association targets first;
            # invalidating the parent must not autosave a failed new paycheck.
            @pay_period.association(:payroll_items).reset
            @pay_period.invalidate_calculation!(
              reason: "Payroll calculation returned employee errors. Resolve them and calculate again before approval."
            )
          end
          @worksheet_drafts.after_calculate!(
            failed_employee_ids: results[:errors].map { |error| error[:employee_id] },
            processed_employee_ids: employee_ids
          )

          # Preserve the request outcome for the after-action audit hook. The
          # review revision service reloads the pay period, so saved_changes is
          # not a reliable description of what this request accomplished.
          @payroll_audit_results = results

          render json: {
            pay_period: pay_period_json(@pay_period, include_items: true),
            results: results
          }
        rescue PayrollGoLiveGate::BlockedError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # PATCH /api/v1/admin/pay_periods/:id/worksheet_draft
        # Autosave and Save draft. Both expected_lock_version (blank when no
        # draft exists yet) and expected_worksheet_revision must match.
        def save_worksheet_draft
          return render_worksheet_drafts_off unless @worksheet_drafts.firm_ops_on?

          @worksheet_drafts.save!(params[:payload], worksheet_expectation)
          render json: PayPeriodWorksheetDrafts.json(@pay_period, firm_ops_on: true)
        end

        # DELETE /api/v1/admin/pay_periods/:id/worksheet_draft
        def discard_worksheet_draft
          return render_worksheet_drafts_off unless @worksheet_drafts.firm_ops_on?

          @worksheet_drafts.discard!(worksheet_expectation)
          render json: PayPeriodWorksheetDrafts.json(@pay_period, firm_ops_on: true)
        end

        # GET /api/v1/admin/pay_periods/:id/comparison
        def comparison
          if @pay_period.training_practice? && @pay_period.draft?
            return render json: {
              error: "Calculate this practice payroll before revealing its training benchmark"
            }, status: :unprocessable_entity
          end

          render json: PayPeriodComparisonBuilder.new(@pay_period).call
        end

        def client_review
          review_package = @pay_period.payroll_review_packages.current
                                      .includes(:generated_by, :approved_by, :approval_recorded_by, :changes_requested_by)
                                      .order(revision: :desc).first
          render json: {
            payroll_review: PayrollReview::PackagePresenter.call(review_package),
            client_approval_required: @pay_period.client_payroll_approval_required?,
            authorized_client_approvers: authorized_client_approvers
          }
        end

        def override_client_approval
          require_direct_recent_verification!
          return if performed?

          package = PayrollReview::RevisionService.new(pay_period: @pay_period, actor: current_user).override!(
            revision_id: params[:revision_id], acknowledgement: params[:acknowledgement], override_reason: params[:override_reason]
          )
          render json: { payroll_review: PayrollReview::PackagePresenter.call(package) }
        rescue PayrollReview::RevisionService::TimeChangedError => e
          render json: { error: e.staff_message, code: e.code }, status: :conflict
        rescue PayrollReview::RevisionService::StaleRevisionError => e
          render json: { error: e.message, code: "stale_payroll_review_revision" }, status: :unprocessable_entity
        rescue PayrollReview::RevisionService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def record_client_approval
          require_direct_recent_verification!
          return if performed?

          approver = authorized_client_approver!(params[:client_approver_id])
          review_package = PayrollReview::RevisionService.new(pay_period: @pay_period, actor: current_user).approve!(
            approver: approver,
            recorded_by: current_user,
            method: "email_attestation",
            acknowledgement: params[:acknowledgement],
            notes: params[:notes],
            evidence_reference: params[:evidence_reference],
            revision_id: params[:revision_id]
          )
          render json: { payroll_review: PayrollReview::PackagePresenter.call(review_package) }
        rescue PayrollReview::RevisionService::TimeChangedError => e
          render json: { error: e.staff_message, code: e.code }, status: :conflict
        rescue PayrollReview::RevisionService::Error, ActiveRecord::RecordNotFound => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:id/approve
        def approve
          lifecycle_service.approve!
          render json: { pay_period: pay_period_json(@pay_period) }
        rescue ActiveRecord::RecordInvalid, PayPeriodLifecycleService::Error => e
          guidance = if PriorProviderHistory::Discovery.available?(current_company, period: @pay_period)
            " Were these already paid by a previous provider? Record them as prior-provider history from this client's pay runs."
          end
          render json: { error: "#{e.message}#{guidance}", **document_block_json(e) }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:id/unapprove
        # Roll back an approved pay period to calculated status.
        def unapprove
          # "Unapprove to make changes" sends the change request it acts on.
          lifecycle_service.unapprove!(reason: AdminOverrideService.reason!(params[:reason]),
            change_request_revision_id: params[:change_request_revision_id].presence)
          render json: { pay_period: pay_period_json(@pay_period) }
        rescue PayrollReview::RevisionService::ChangeRequestNotOpenError => e
          render json: { error: e.message, code: e.code }, status: :conflict
        rescue ArgumentError, PayPeriodLifecycleService::Error, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:id/commit
        # Final lock - no more changes allowed
        def commit
          service = lifecycle_service
          service.commit!(
            acknowledged_outstanding_file_request_ids: params[:acknowledged_outstanding_file_request_ids],
            # Only an older open tab leaves the states out; a null one is malformed, not absent.
            **(params.key?(:acknowledged_outstanding_file_request_states) ?
              { acknowledged_outstanding_file_request_states: params[:acknowledged_outstanding_file_request_states] } : {}),
            expected_next_check_number: params[:expected_next_check_number],
            expected_reused_check_numbers: params[:expected_reused_check_numbers],
            acknowledged_verification_items: params[:acknowledged_verification_items]
          )
          @acknowledged_outstanding_file_requests = service.acknowledged_outstanding_file_requests
          @acknowledged_verification_items = service.acknowledged_verification_items
          render json: { pay_period: pay_period_json(@pay_period) }
        rescue PayPeriodLifecycleService::CommitConflict => e
          render json: { error: e.message, code: e.code, details: e.details.presence }.compact, status: :conflict
        rescue PayPeriodCorrectionService::CorrectionError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue PayrollLiabilityPostingService::Error => e
          render json: { error: "Payroll liability posting failed: #{e.message}" }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.join(", ") }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue PayPeriodLifecycleService::Error => e
          render json: { error: e.message, **document_block_json(e) }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/pay_periods/:id/promoted_payment_preview
        # Read-only verification for a promoted payroll that was recorded as
        # historical but is actually unpaid and must issue paper checks here.
        def promoted_payment_preview
          preview = MigrationPromotion::PreparePaymentIssuance.new(
            pay_period: @pay_period,
            actor: current_user
          ).preview
          render json: { promoted_payment: preview }
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:id/prepare_promoted_payment
        # Assigns paper-check numbers exactly once without replaying the YTD,
        # loan, or liability effects already recorded by promotion.
        def prepare_promoted_payment
          result = MigrationPromotion::PreparePaymentIssuance.new(
            pay_period: @pay_period,
            actor: current_user,
            acknowledgement: params[:acknowledgement],
            starting_check_number: params[:starting_check_number],
            check_date: params[:check_date],
            ip_address: request.remote_ip
          ).call
          render json: {
            promoted_payment: result,
            pay_period: pay_period_json(@pay_period.reload, include_items: true)
          }
        rescue ArgumentError, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # PATCH /api/v1/admin/pay_periods/:id/correct_pay_date
        #
        # Date-only correction for a committed payroll run. This does not
        # recalculate payroll dollars; it fixes the pay period date, any matching
        # check override dates, matching linked non-employee check dates, and the
        # stored YTD display snapshots used on generated stubs.
        def correct_pay_date
          result = nil
          PayPeriod.transaction(requires_new: true) do
            result = PayPeriodPayDateCorrectionService.call(
              pay_period: @pay_period,
              new_pay_date: params[:pay_date],
              reason: params[:reason],
              actor: current_user
            )

            unless result.noop
              AuditLog.record!(
                user:        current_user,
                company_id:  current_company_id,
                action:      "correct_committed_pay_date",
                record_type: "PayPeriod",
                record_id:   @pay_period.id,
                metadata:    {
                  old_pay_date: result.old_pay_date,
                  new_pay_date: result.new_pay_date,
                  reason: params[:reason].to_s.strip,
                  payroll_items_updated: result.payroll_items_updated,
                  non_employee_checks_updated: result.non_employee_checks_updated
                },
                ip_address:  request.remote_ip,
                user_agent:  request.user_agent
              )
            end
          end

          @pay_period.reload
          render json: {
            pay_period: pay_period_json(@pay_period),
            correction: {
              old_pay_date: result.old_pay_date,
              new_pay_date: result.new_pay_date,
              payroll_items_updated: result.payroll_items_updated,
              non_employee_checks_updated: result.non_employee_checks_updated,
              noop: result.noop
            }
          }
        rescue PayPeriodPayDateCorrectionService::Error, PayrollLiabilityPostingService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.join(", ") }, status: :unprocessable_entity
        end

        # ----------------------------------------------------------------
        # CPR-71: Payroll Correction Workflow
        # ----------------------------------------------------------------

        # POST /api/v1/admin/pay_periods/:id/void
        #
        # Voids a committed pay period. Reverses YTD totals and writes an
        # immutable correction audit event. Requires a mandatory reason.
        def complete_rollback_review
          skip_default_audit_log!
          AdminOverrideService.complete_rollback_review!(period: @pay_period, actor: current_user,
            impersonated: impersonated_session?, reason: params[:reason], review_id: params[:review_id])
          render json: { pay_period: pay_period_json(@pay_period.reload) }
        rescue ArgumentError => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        def retry_stuck_job
          skip_default_audit_log!
          require_direct_recent_verification!(impersonation_error: "Exit Sign in as before retrying a job.")
          return if performed?
          return render json: { error: "Select a client first." }, status: :unprocessable_entity unless current_company

          AdminOverrideService.retry_job!(company: current_company, actor: current_user,
            verified: MfaPolicy.recently_step_up_verified?(@clerk_token_payload),
            impersonated: impersonated_session?, job_key: params[:job], reason: params[:reason])
          render json: { status: "queued" }, status: :accepted
        rescue ActiveJob::EnqueueError
          render json: { error: "The retry request was recorded but the job could not be queued." }, status: :service_unavailable
        rescue ArgumentError => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        def void
          return unless rollback_verification_passed?

          event = rollback_payroll!
          render json: { pay_period: pay_period_json(@pay_period.reload), correction_event: correction_event_json(event) }
        rescue ArgumentError, PayPeriodCorrectionService::CorrectionError, PayrollLiabilityPostingService::Error, ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:id/create_correction_run
        #
        # Creates a new draft pay period that corrects a voided period.
        # The source period must be voided and not already superseded.
        # The new period copies employee list from source for easy adjustment.
        def create_correction_run
          reason = params[:reason].to_s.strip
          if reason.blank?
            return render json: { error: "A reason is required to create a correction run" }, status: :unprocessable_entity
          end

          begin
            new_start_date = parse_iso_date_param(params[:start_date])
            new_end_date   = parse_iso_date_param(params[:end_date])
            new_pay_date   = parse_iso_date_param(params[:pay_date])

            correction_run = PayPeriodCorrectionService.create_correction_run!(
              source_pay_period: @pay_period,
              actor:             current_user,
              reason:            reason,
              new_start_date:    new_start_date,
              new_end_date:      new_end_date,
              new_pay_date:      new_pay_date,
              notes:             params[:notes]
            )

            begin
              AuditLog.record!(
                user:        current_user,
                company_id:  current_company_id,
                action:      "create_correction_run",
                record_type: "PayPeriod",
                record_id:   @pay_period.id,
                metadata:    { reason: reason, correction_run_id: correction_run.id },
                ip_address:  request.remote_ip,
                user_agent:  request.user_agent
              )
              skip_default_audit_log!
            rescue StandardError => e
              Rails.logger.error("[CPR-71] AuditLog create_correction_run failed for pay_period=#{@pay_period.id}: #{e.class}: #{e.message}")
              AuditLogFailure.report(e, doing: "Writing an activity log entry", action: "create_correction_run")
            end

            @pay_period.reload
            render json: {
              source_pay_period: pay_period_json(@pay_period),
              correction_run:    pay_period_json(correction_run)
            }, status: :created
          rescue PayPeriodCorrectionService::NotVoidedError => e
            render json: { error: e.message }, status: :unprocessable_entity
          rescue PayPeriodCorrectionService::AlreadySupersededError => e
            render json: { error: e.message }, status: :unprocessable_entity
          rescue PayPeriodCorrectionService::CorrectionError => e
            render json: { error: e.message }, status: :unprocessable_entity
          rescue ActiveRecord::RecordInvalid => e
            render json: { error: e.record.errors.full_messages.join(", ") }, status: :unprocessable_entity
          rescue ArgumentError => e
            render json: { error: "Invalid date: #{e.message}" }, status: :unprocessable_entity
          end
        end

        # GET /api/v1/admin/pay_periods/:id/correction_history
        #
        # Returns the full correction audit trail for a pay period:
        # events where it is the source and events where it is the result.
        def correction_history
          events = PayPeriodCorrectionService.audit_trail(@pay_period)

          render json: {
            pay_period:        pay_period_correction_summary_json(@pay_period),
            correction_events: events.map { |e| correction_event_json(e) }
          }
        end

        # ----------------------------------------------------------------
        # Per-employee corrective paycheck (off-cycle supplemental period)
        # ----------------------------------------------------------------

        # POST /api/v1/admin/pay_periods/:id/corrective_paycheck_preview
        # Body: { employee_id, corrected_inputs: {...} }
        # Returns the original snapshot, recomputed corrected snapshot,
        # and per-field deltas — without persisting anything.
        def corrective_paycheck_preview
          employee = current_company.employees.find_by(id: params[:employee_id])
          unless employee
            return render json: { error: "Employee not found in this company" }, status: :not_found
          end

          preview = IssueCorrectivePaycheckService.preview(
            original_pay_period: @pay_period,
            employee:            employee,
            corrected_inputs:    permit_corrective_paycheck_inputs,
            pay_date: params[:pay_date]
          )

          render json: preview
        rescue IssueCorrectivePaycheckService::PayDateQuarterError => e
          render json: { error: e.message, **e.details }, status: :unprocessable_entity
        rescue IssueCorrectivePaycheckService::CorrectionError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:id/corrective_paychecks
        # Body: { employee_id, corrected_inputs: {...}, expected_review_digest, pay_date, reason, notes }
        # Creates and commits a supplemental pay_period containing one
        # corrective payroll_item linked to the original. Returns the
        # supplemental pay_period and the corrective item.
        def corrective_paychecks
          employee = current_company.employees.find_by(id: params[:employee_id])
          unless employee
            return render json: { error: "Employee not found in this company" }, status: :not_found
          end

          if params[:expected_review_digest].blank?
            return render json: { error: "Refresh the correction preview and review the current remaining balance before issuing this correction" }, status: :unprocessable_entity
          end

          supplemental, corrective_item = IssueCorrectivePaycheckService.issue!(
            original_pay_period: @pay_period,
            employee:            employee,
            corrected_inputs:    permit_corrective_paycheck_inputs,
            pay_date:            params[:pay_date],
            reason:              params[:reason],
            actor:               current_user,
            notes:               params[:notes],
            expected_review_digest: params[:expected_review_digest],
            high_hours_confirmation: high_hours_confirmation(employee.id)
          )

          render json: {
            supplemental_pay_period: pay_period_json(supplemental, include_items: true),
            corrective_payroll_item: payroll_item_summary_json(corrective_item),
            original_pay_period_id:  @pay_period.id,
            # The payroll's Guam income tax as it stands now that this
            # correction is in, counting anyone else's issued meanwhile.
            income_tax: IssueCorrectivePaycheckService.income_tax_deposit_figures(@pay_period.reload)
          }, status: :created
        rescue IssueCorrectivePaycheckService::PayDateQuarterError => e
          render json: { error: e.message, **e.details }, status: :unprocessable_entity
        rescue IssueCorrectivePaycheckService::CorrectionError, PayrollLiabilityPostingService::Error, ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: e.record.errors.full_messages.join(", ") }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/pay_periods/:id/supplemental_pay_periods
        # Lists supplemental periods that correct this period (and a one-line
        # summary of each — handy for the "Linked Corrections" UI section).
        def supplemental_pay_periods
          unless @pay_period.regular_cycle?
            return render json: { error: "Only regular pay periods have supplementals" }, status: :unprocessable_entity
          end

          # Eager-load `payroll_items: :employee` so `supplemental_summary_json`
          # can call `item.employee_full_name` without firing one
          # `SELECT employees.*` query per payroll_item (N+1).
          supplementals = @pay_period.supplemental_pay_periods
                                      .includes(payroll_items: :employee)
          render json: {
            supplemental_pay_periods: supplementals.map { |sp| supplemental_summary_json(sp) }
          }
        end

        FIT_DRAFT_MESSAGE = "FIT tax deposit check saved as a draft without a number. Enter and confirm its check number before printing."
        FIT_PAID_WITHOUT_NUMBER_MESSAGE = "This pay run's FIT tax deposit check is already paid without a check number. " \
          "It stays as a record of the payment; a paid check's number can't be added or changed."
        FIT_PRINTED_WITHOUT_NUMBER_MESSAGE = "This pay run's FIT tax deposit check was printed without a check number, " \
          "so its number can't be added. Void it and create a new check instead."

        # POST /api/v1/admin/pay_periods/:id/generate_fit_check
        def generate_fit_check
          Company.transaction do
            # The check write lock first: this creates the FIT check.
            CheckWriteLock.lock!(company_id: @pay_period.company_id, pay_period_ids: [ @pay_period.id ])
            @pay_period.reload
            generate_locked_fit_check
          end
        rescue PayrollLiabilityCheckAllocationService::Error, PayrollLiabilityPostingService::Error => e
          render json: { error: "FIT payment could not be connected to payroll liabilities: #{e.message}" },
                 status: :unprocessable_entity
        end

        private

        def generate_locked_fit_check
          if @pay_period.voided?
            return render json: { error: "Cannot generate a FIT check for a voided payroll" }, status: :unprocessable_entity
          end

          unless @pay_period.status == "committed"
            return render json: { error: "FIT check can only be generated for committed pay periods" }, status: :unprocessable_entity
          end

          fit_query = {
            pay_period: @pay_period,
            company_id: @pay_period.company_id,
            auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES[:fit_deposit],
            voided: false
          }

          existing = NonEmployeeCheck.find_by(fit_query)
          if (proof = RemittanceSettlements::FitCheckStatus.for(@pay_period, automatic_check_exists: existing.present?))
            # Nothing was generated: the pay run's Activity says so only when a check is.
            @skip_default_audit_log = true
            return render json: proof, status: proof.key?(:error) ? :unprocessable_entity : :ok
          end

          caught_up = CheckCatchUp.current.where(company_id: @pay_period.company_id, pay_period_id: @pay_period.id)
          if existing&.paid_at || caught_up.exists?(non_employee_check_id: NonEmployeeCheck.active.select(:id))
            # The payment that already paid FIT: the pay run's own FIT check,
            # or one linked to this pay run through the paper-check catch-up
            # (a standalone historical payment, FIT first).
            paid = existing if existing&.paid_at
            paid ||= NonEmployeeCheck.active.where(company_id: @pay_period.company_id, id: caught_up.select(:non_employee_check_id))
              .order(Arel.sql("CASE WHEN check_type = 'tax_deposit' THEN 0 ELSE 1 END"), :id).first
            # A paid check with no number is history, not a draft: its number
            # is locked, so it gets its own answer and nothing offers to fill one in.
            if paid&.paid_at.present? && paid.check_number.blank?
              return render json: {
                error: FIT_PAID_WITHOUT_NUMBER_MESSAGE,
                outcome: "paid_without_number",
                check_id: paid.id,
                check_number: nil,
                created: false,
                number_assigned: false
              }, status: :unprocessable_entity
            end

            return render json: { error: "FIT was already paid. Review the existing payment." }, status: :unprocessable_entity
          end

          if existing
            connected = !existing.payroll_liability_check_allocations.exists?
            PayrollLiabilityFitPaymentConnector.connect!(
              non_employee_check: existing,
              pay_period: @pay_period,
              actor: current_user
            )
            # An unnumbered FIT check stays a draft: its number is entered
            # and confirmed in the check-number field, never assigned here.
            existing.reload
            # No check was generated. Activity records connecting an existing
            # check to the payroll's liabilities, and nothing for a no-op.
            if connected && existing.payroll_liability_check_allocations.exists?
              @default_audit_action_override = "pay_periods#connected_fit_check"
            else
              @skip_default_audit_log = true
            end
            # A printed check with no number isn't a draft either: its number
            # is locked, so nothing offers to fill one in. (A paid one was
            # answered above.)
            if existing.check_number.blank? && existing.printed_at.present?
              return render json: {
                message: FIT_PRINTED_WITHOUT_NUMBER_MESSAGE,
                outcome: "printed_without_number",
                check_id: existing.id,
                check_number: nil,
                created: false,
                number_assigned: false
              }
            end

            # An electronic FIT payment (EFTPS) is never numbered: report it
            # as existing, never as a draft to fill in.
            if existing.payment_method != "check"
              return render json: {
                message: "FIT tax deposit is already recorded as an electronic payment (#{existing.payment_method.upcase})",
                outcome: "existing",
                check_id: existing.id,
                check_number: nil,
                created: false,
                number_assigned: false
              }
            end

            return render json: {
              message: existing.check_number.present? ? "FIT tax deposit check already exists" : FIT_DRAFT_MESSAGE,
              outcome: existing.check_number.present? ? "existing" : "draft",
              check_id: existing.id,
              check_number: existing.check_number,
              created: false,
              number_assigned: false
            }
          end

          committed_items = @pay_period.payroll_items.financially_reportable.to_a
          create_fit_tax_deposit_check!(committed_items)

          fit_check = NonEmployeeCheck.find_by(fit_query)
          if fit_check
            render json: {
              message: FIT_DRAFT_MESSAGE,
              outcome: "draft",
              check_id: fit_check.id,
              check_number: fit_check.check_number,
              created: true,
              number_assigned: false
            }
          else
            render json: { error: "No FIT withholding to create a check for (total is $0)" }, status: :unprocessable_entity
          end
        end

        # Both full-run calculation paths use this decision under the financial
        # lock. Refresh must check before invalidating approval or changing scope.
        def source_coverage_acknowledged?
          return true unless PayrollSourceCoverage.acknowledgement_required?(@pay_period)
          return true if params[:source_coverage_acknowledged] == true && params[:source_coverage_reason].to_s.strip.present?

          render json: { error: "Enter a reason and acknowledge that hourly employees from time tracking will be missing unless entered manually.",
                         code: "source_coverage_acknowledgement_required" }, status: :unprocessable_entity
          false
        end

        def audit_record
          @pay_period
        end

        def audit_record_changes
          return AuditRecordSnapshot.changes_for(@pay_period) unless @pay_period_audit_before_values

          AuditRecordSnapshot.changes_from(@pay_period, @pay_period_audit_before_values)
        end

        def audit_record_metadata(record)
          return {} unless record.is_a?(PayPeriod)
          return {} unless %w[run_payroll refresh_setup add_usual_pay approve unapprove commit void].include?(action_name)

          summary = AuditRecordSnapshot.pay_period_business_summary(record)
          if %w[run_payroll refresh_setup add_usual_pay].include?(action_name) && defined?(@payroll_audit_results) && @payroll_audit_results
            summary[:employees_processed] = @payroll_audit_results.fetch(:success, []).size
            summary[:employees_failed] = @payroll_audit_results.fetch(:errors, []).size
            summary[:outcome] = summary[:employees_failed].positive? ? "partial" : "completed"
          end

          metadata = { business_summary: summary }
          if action_name == "commit" && @acknowledged_outstanding_file_requests.present?
            metadata[:acknowledge_outstanding_file_requests] = true
            metadata[:acknowledged_outstanding_file_request_ids] = @acknowledged_outstanding_file_requests.pluck(:id)
            metadata[:outstanding_file_requests] = @acknowledged_outstanding_file_requests
          end
          if action_name == "commit" && @acknowledged_verification_items.present?
            metadata[:acknowledged_verification_item_ids] = @acknowledged_verification_items.pluck(:id)
            metadata[:acknowledged_verification_items] = @acknowledged_verification_items
          end
          if action_name == "add_usual_pay" && @adding_usual_pay.present?
            metadata[:usual_pay_employee_ids] = @adding_usual_pay
          end
          if action_name == "run_payroll" && @payroll_input_changes.present?
            metadata[:input_change_count] = @payroll_input_changes.size
            metadata[:input_changes] = @payroll_input_changes.first(AUDITED_INPUT_CHANGE_LIMIT)
          end
          if %w[run_payroll refresh_setup add_usual_pay].include?(action_name) && params[:source_coverage_reason].present?
            metadata[:source_coverage_reason] = params[:source_coverage_reason].to_s.strip.truncate(1000)
            metadata[:source_coverage_acknowledged] = params[:source_coverage_acknowledged] == true
          end
          if %w[run_payroll refresh_setup add_usual_pay].include?(action_name) && defined?(@payroll_review_package) && @payroll_review_package
            metadata[:review_revision] = {
              id: @payroll_review_package.id,
              revision: @payroll_review_package.revision,
              calculation_checksum: @payroll_review_package.calculation_checksum
            }
          end
          metadata
        end

        AUDITED_INPUT_CHANGE_LIMIT = 25
        # What staff enter on the calculation worksheet. Fields the calculator
        # writes itself (loan_payment, pay_rate, withholding) are left out so a
        # calculation never reports entries nobody made.
        AUDITED_INPUT_FIELDS = %w[
          salary_override hours_worked overtime_hours holiday_hours pto_hours bonus
          reported_tips tips_paid_out service_charge_wages loan_deduction
        ].freeze

        # Hours and amounts saved before this calculation, keyed by employee,
        # so the audit can say whose entries the calculation changed.
        def payroll_input_snapshots
          @pay_period.payroll_items.select(:id, :employee_id, *AUDITED_INPUT_FIELDS).to_h do |item|
            [ item.employee_id, AUDITED_INPUT_FIELDS.index_with { |field| item.public_send(field) } ]
          end
        end

        def track_payroll_input_change(payroll_item, employee, before)
          after = AUDITED_INPUT_FIELDS.index_with { |field| payroll_item.public_send(field) }
          before ||= {}
          changed = AUDITED_INPUT_FIELDS.reject { |field| before[field].to_s.to_d == after[field].to_s.to_d }
          return if changed.empty?

          @payroll_input_changes << {
            employee_id: employee.id, employee_name: employee.full_name,
            before_values: before.slice(*changed).transform_values(&:to_s),
            after_values: after.slice(*changed).transform_values(&:to_s)
          }
        end

        def with_financial_pay_period_lock
          PayPeriodWorksheetDrafts.with_lock(@pay_period, actor: current_user, requires_new: true) do |drafts|
            @worksheet_drafts = drafts
            yield
          end
        end

        def worksheet_expectation
          PayPeriodWorksheetDrafts.expectation(params)
        end

        def render_worksheet_drafts_off
          render json: { error: "Saved worksheet drafts are not turned on for this client.", code: "module_off" }, status: :forbidden
        end

        def lifecycle_service
          PayPeriodLifecycleService.new(
            pay_period: @pay_period,
            actor: current_user,
            ip_address: request.remote_ip
          )
        end

        # Strong-params extraction for the corrective-paycheck endpoints'
        # `corrected_inputs` payload.
        #
        # Functionally, the service layer already does
        # `(corrected_inputs || {}).symbolize_keys.slice(*CORRECTABLE_INPUT_FIELDS)`
        # — so `to_unsafe_h` here was *safe*, but it bypassed the
        # strong-params discipline the rest of the API follows and
        # tripped Greptile's "unfiltered params" signal.
        #
        # This helper expresses the contract at the controller boundary:
        # scalar correctable fields are explicitly permitted; the
        # `custom_earnings` array is permitted with its known shape
        # (`[{label, amount}, ...]`); and `custom_columns_data` — a
        # JSONB hash whose top-level keys are operator-configured per
        # company and whose values may themselves be nested (e.g.
        # `wage_rate_hours: [...]`) — is read via `to_unsafe_h` *only*
        # after the parent permit call has already narrowed the surface.
        # Anything outside the allow-list is dropped at this layer.
        def permit_corrective_paycheck_inputs
          raw = params[:corrected_inputs]
          return {} if raw.blank?

          raw = ActionController::Parameters.new(raw) unless raw.is_a?(ActionController::Parameters)

          scalar_fields = IssueCorrectivePaycheckService::CORRECTABLE_INPUT_FIELDS -
                          %i[custom_earnings custom_deductions custom_columns_data]

          permitted = raw.permit(
            *scalar_fields,
            custom_earnings: [ :label, :amount ],
            custom_deductions: [ :label, :amount ],
            payroll_adjustments: [ :label, :amount, :treatment, :notes, :active ]
          ).to_h

          if raw[:custom_columns_data].present?
            nested = raw[:custom_columns_data]
            permitted["custom_columns_data"] = nested.is_a?(ActionController::Parameters) ?
              nested.to_unsafe_h : nested
          end

          # Saved pay line amounts by key. Passed whole so the service refuses
          # anything else in a line (a new name or tax treatment) out loud.
          if raw.key?(:pay_lines)
            lines = raw[:pay_lines]
            permitted["pay_lines"] = lines.is_a?(Array) ?
              lines.map { |line| line.is_a?(ActionController::Parameters) ? line.to_unsafe_h : line } : lines
          end

          permitted
        end

        def create_fit_tax_deposit_check!(items)
          return if NonEmployeeCheck.exists?(
            pay_period: @pay_period,
            company_id: @pay_period.company_id,
            auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES[:fit_deposit],
            voided: false
          )

          w2_items = items.select { |i| i.employment_type != "contractor" && i.payroll_included? }
          total_fit = w2_items.sum(&:total_income_tax_withheld)
          return if total_fit <= 0

          NonEmployeeCheck.transaction(requires_new: true) do
            check = NonEmployeeCheck.create!(
              pay_period: @pay_period,
              company_id: @pay_period.company_id,
              payable_to: "Treasurer of Guam",
              amount: total_fit,
              # A draft: the check number is confirmed before printing.
              check_number: nil,
              check_type: "tax_deposit",
              auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES[:fit_deposit],
              payment_period_type: "pay_period",
              payment_date: @pay_period.pay_date,
              memo: "FIT Withholding · PPE #{@pay_period.end_date.strftime('%m/%d/%Y')} · Form 500",
              description: "Auto-generated Federal Income Tax deposit (remit to Guam DRT via Form 500)",
              created_by: current_user
            )
            PayrollLiabilityFitPaymentConnector.connect!(
              non_employee_check: check,
              pay_period: @pay_period,
              actor: current_user
            )
          end
        rescue ActiveRecord::RecordNotUnique
          # Concurrent request already created the check — safe to ignore
        end

        def pay_period_aggregates(pay_period)
          items = pay_period.payroll_items
          if items.loaded?
            arr = items.to_a.reject { |item| !item.payroll_included? || item.legacy_disposition.present? }
            {
              count: arr.size,
              gross: arr.sum { |i| i.gross_pay.to_f },
              net: arr.sum { |i| i.net_pay.to_f },
              employer_ss: arr.sum { |i| i.employer_social_security_tax.to_f },
              employer_medicare: arr.sum { |i| i.employer_medicare_tax.to_f }
            }
          else
            row = items.financially_reportable.reportable.pick(
              Arel.sql("COUNT(*)"),
              Arel.sql("COALESCE(SUM(gross_pay), 0)"),
              Arel.sql("COALESCE(SUM(net_pay), 0)"),
              Arel.sql("COALESCE(SUM(employer_social_security_tax), 0)"),
              Arel.sql("COALESCE(SUM(employer_medicare_tax), 0)")
            )
            {
              count: row[0].to_i,
              gross: row[1].to_f,
              net: row[2].to_f,
              employer_ss: row[3].to_f,
              employer_medicare: row[4].to_f
            }
          end
        end

        def set_pay_period
          # `:supplemental_pay_periods` is eager-loaded so that
          # `pay_period_json` can call `pay_period.supplemental_pay_periods.size`
          # for the `supplemental_pay_periods_count` field without firing an
          # extra `SELECT COUNT(*)` query on every show/update/etc. request.
          @pay_period = PayPeriod
            .includes({ payroll_items: :legacy_disposition }, :voided_by, :source_pay_period, :company_workweek,
                      :correction_events, :supplemental_pay_periods)
            .find(params[:id])

          # Capture the business record before custom lifecycle actions run.
          # Several services reload the model, which clears saved_changes even
          # though the request made a meaningful state transition.
          @pay_period_audit_before_values = AuditRecordSnapshot.values_for(@pay_period)

          unless @pay_period.company_id == current_company_id
            render json: { error: "Pay period not found" }, status: :not_found
          end
        end

        def pay_period_params
          params.require(:pay_period).permit(
            :start_date, :end_date, :pay_date, :notes, :starting_check_number,
            :run_purpose, :includes_base_salary, :includes_recurring_items
          )
        end

        def refresh_scope_attributes
          %i[includes_base_salary includes_recurring_items].each_with_object({}) do |key, attrs|
            next unless params.key?(key)
            value = params[key]
            raise ArgumentError, "#{key} must be true or false" unless [ true, false, "true", "false" ].include?(value)
            attrs[key] = ActiveModel::Type::Boolean.new.cast(value)
          end
        end

        def rollback_verification_passed?
          require_direct_recent_verification!(impersonation_error: "Exit Sign in as before rolling back payroll.")
          !performed?
        end

        def rollback_payroll!(reopen: false)
          AdminOverrideService.rollback_payroll!(pay_period: @pay_period, actor: current_user,
            verified: MfaPolicy.recently_step_up_verified?(@clerk_token_payload), impersonated: impersonated_session?,
            reason: params[:reason], confirmation: params[:confirmation], reopen: reopen,
            scope_attributes: reopen ? refresh_scope_attributes : {},
            unpaid_acknowledgement: [ true, "true" ].include?(params[:unpaid_acknowledgement]),
            acknowledge_later_runs: [ true, "true" ].include?(params[:acknowledge_later_runs]),
            check_number_releases: release_confirmations)
        end

        def release_confirmations
          return unless params.key?(:check_number_releases)

          raw = params[:check_number_releases]
          unless raw.is_a?(Array) && raw.all? { |entry| entry.is_a?(ActionController::Parameters) }
            raise ArgumentError, "Review each check before releasing its number"
          end
          raw.map { |entry| entry.permit(:payroll_item_id, :token, :confirmation).to_h }
        end

        def purpose_fields_submitted?
          submitted = params.fetch(:pay_period, {})
          submitted.key?(:run_purpose) || submitted.key?("run_purpose") ||
            submitted.key?(:includes_base_salary) || submitted.key?("includes_base_salary") ||
            submitted.key?(:includes_recurring_items) || submitted.key?("includes_recurring_items")
        end

        def apply_starting_check_number!(value, company:)
          unless StaffRolePolicy.allowed?(current_user, :manage_client_check_settings, company: company)
            raise ArgumentError, "Manager, admin, or Client management access required to change the starting check number"
          end
          new_number = value.to_s.strip
          raise ArgumentError, "Starting check number must be numeric" unless new_number.match?(/\A\d+\z/)

          number = new_number.to_i
          raise ArgumentError, "Starting check number must be greater than 0" if number < 1
          raise ArgumentError, "Starting check number cannot exceed 9,999,999" if number > 9_999_999

          issued = PayrollItem.where(company_id: current_company_id, check_number: new_number).exists? ||
            NonEmployeeCheck.where(company_id: current_company_id, check_number: new_number).exists?
          raise ArgumentError, "Check number #{new_number} is already used" if issued

          company.update!(next_check_number: number)
        end

        def client_files_summary(pay_period)
          period = pay_period.client_submission_period
          source = period&.current_submission
          return unless source

          imported = PayrollSubmissionImport.where(current_submission_id: source.id).where.not(applied_at: nil).exists?
          { period_id: period.id, revision: source.revision, submission_id: source.id,
            submitted_at: source.submitted_at, status: imported ? "imported" : period.pending_source_review? ? "waiting" : "set aside",
            blocks_calculation: pay_period.pending_portal_submission? }
        end

        # People whose raise is on the client's files but not approved or
        # declined, so their row can say the old rate is still used.
        def client_raises_waiting(pay_period)
          pay_period.client_submission_periods.flat_map do |period|
            PayrollSubmissions::Raises.new(period: period).waiting.map { |row| { employee_id: row["employee_id"], period_id: period.id } }
          end
        end

        def check_number_summary(pay_period)
          company = pay_period.company
          maxima = [ PayrollItem, NonEmployeeCheck ].map do |model|
            model.where(company_id: company.id).where("check_number ~ ?", "^[0-9]+$")
              .maximum(Arel.sql("CAST(check_number AS numeric)"))
          end
          maxima << PayrollItem.where(company_id: company.id).where("replaced_check_number ~ ?", "^[0-9]+$")
            .maximum(Arel.sql("CAST(replaced_check_number AS numeric)"))
          {
            next_check_number: company.next_check_number,
            last_used_check_number: maxima.compact.max&.to_i,
            can_change: StaffRolePolicy.allowed?(current_user, :manage_client_check_settings, company: company)
          }.tap do |summary|
            if pay_period.correction_run?
              items = pay_period.payroll_items.financially_reportable.reportable.order(:employee_id, :id).to_a
              summary[:reused_check_numbers] = CheckNumberReleaseReuse.plan(pay_period, items).map do |id, number|
                { payroll_item_id: id, check_number: number }
              end
            end
          end
        end

        def annual_fica_review_path(pay_period)
          year = pay_period.pay_date.year
          first_year = YearEnd::Checklist::FIRST_TAX_YEAR
          return unless year.between?(first_year, [ first_year, PayrollBusinessClock.today.year ].max)
          return unless StaffRolePolicy.allowed?(current_user, :view_record_activity)

          "/companies/#{pay_period.company_id}/year-end?year=#{year}#payroll-history-review"
        end

        def admin_rollback_recorded?(period)
          rollback_ids = [ (period.id if period.voided?), period.source_pay_period_id ].compact
          return false if rollback_ids.empty?

          AdminOverride.exists?(company_id: period.company_id, subject_type: "PayPeriod",
            subject_id: rollback_ids, action: %w[void_pay_period reopen_unpaid])
        end

        def wage_warnings_for(pay_period)
          PayrollWageWarnings.new(pay_period).warnings(audit_logs: pay_period_audit_logs(pay_period))
        end

        def hours_sources_json(pay_period)
          source = pay_period.resolved_primary_hours_source
          HoursSources::Configuration.new(pay_period.company).payload(primary: source) if source.present?
        end

        # Display reads of module switches share one query per company for the request, so a
        # detail read doesn't ask once per key (the detail query count is bounded in its spec).
        def module_switch_on?(company, key)
          ModuleSwitch.on_among?(company, key, open_module_switches(company))
        end

        # One read of the company's open switches per request.
        def open_module_switches(company)
          @open_module_switches ||= {}
          @open_module_switches[company.id] ||= ModuleSwitch.open_activations(company)
        end

        def native_hours_preview_available?(pay_period)
          company = pay_period.company
          return false unless company&.active? && company.operating? && !company.practice_copy?
          return false unless module_switch_on?(company, Timekeeping::NativeHoursWorksheetPreview::SWITCH_KEY)
          return false unless Timekeeping::ShiftReview.can_review_company?(
            user: current_user,
            company: company,
            request_method: "GET",
            action_name: "show",
            controller_path: Timekeeping::NativeDayProjection::CONTROLLER_PATH
          ) && StaffRolePolicy.allowed?(current_user, :payroll_operations)

          Timekeeping::ShiftReview.assigned_review_group_ids_for(company: company, actor: current_user).any?
        end

        # Payroll time can pay this run only with dated pay authorization, at a company
        # Timekeeping::NativePayApply accepts (a demo, or a real company that opted in),
        # while any recorded ownership fence says native_active: the same checks as apply.
        def native_time_pay_available?(pay_period)
          company = pay_period.company
          Timekeeping::NativePayApply.company_eligible?(company, activations: open_module_switches(company)) &&
            native_hours_preview_available?(pay_period) &&
            Timekeeping::NativePayApply.fence_problem(company, pay_period: pay_period).nil? &&
            NativeTimePayAuthorization.covering(pay_period.company_id, pay_period.start_date, pay_period.end_date).present?
        end

        def pay_period_json(pay_period, include_items: false, list: false)
          agg = pay_period_aggregates(pay_period)
          lifecycle = pay_period_lifecycle_summary(pay_period)
          fica_review = if action_name == "show"
            # Detail already loaded every item. FICA includes retained rows,
            # but excludes reversals and voided runs, like financially_reportable.
            items = pay_period.payroll_items.to_a
            ActiveRecord::Associations::Preloader.new(records: items, associations: :employee).call
            pay_period.annual_fica_review(items: items.select(&:payroll_included?))
          else
            pay_period.annual_fica_review
          end
          fica_review_note = pay_period.annual_fica_review_note(review: fica_review)

          w4_notices = if include_items && !pay_period.committed?
            W4PendingReview.for_run(pay_period).map { |entry| entry.due_on <= pay_period.pay_date ? entry.overdue_message : entry.notice }
          end

          w4_notices += W4HrTasks.payroll_notices(pay_period) if w4_notices

          json = {
            id: pay_period.id,
            check_number_summary: !list && pay_period.approved? ? check_number_summary(pay_period) : nil,
            client_files: list ? nil : client_files_summary(pay_period),
            source_correction_required: include_items && pay_period.committed? && !pay_period.voided? && TimeTracking::FinancialCorrectionService.required_for?(pay_period),
            company_id: pay_period.company_id,
            start_date: pay_period.start_date,
            end_date: pay_period.end_date,
            pay_date: pay_period.pay_date,
            status: pay_period.status,
            notes: pay_period.notes,
            run_purpose: pay_period.run_purpose,
            late_hours_origin_pay_period_id: pay_period.late_hours_run&.origin_pay_period_id,
            includes_base_salary: pay_period.includes_base_salary,
            includes_recurring_items: pay_period.includes_recurring_items,
            run_purpose_source: pay_period.run_purpose_source,
            parallel_run: pay_period.parallel_run,
            test_workspace_role: pay_period.test_workspace_role,
            test_workspace_source_pay_period_id: pay_period.test_workspace_source_pay_period_id,
            promotion_source_pay_period_id: pay_period.promotion_source_pay_period_id,
            promotion_payment_disposition: pay_period.promotion_payment_disposition,
            promoted_payment_prepared_at: pay_period.promoted_payment_prepared_at,
            promoted_payment_prepared_by_id: pay_period.promoted_payment_prepared_by_id,
            training_baseline_locked: pay_period.training_baseline?,
            company_pay_schedule_id: pay_period.company_pay_schedule_id,
            scheduled_pay_date: pay_period.scheduled_pay_date,
            pay_date_shift_reason: pay_period.pay_date_shift_reason,
            company_workweek_id: pay_period.company_workweek_id,
            compliance_warnings: pay_period.compliance_warnings(fica_review_note: fica_review_note) + Array(w4_notices),
            compensation_warnings: pay_period.mid_period_compensation_warnings,
            annual_fica_review_note: fica_review_note,
            annual_fica_review: fica_review,
            annual_fica_review_path: (annual_fica_review_path(pay_period) if fica_review),
            prior_provider_history_available: PriorProviderHistory::Discovery.available?(pay_period.company, period: pay_period),
            period_description: pay_period.period_description,
            hours_sources: (hours_sources_json(pay_period) unless list),
            native_hours_preview_available: (native_hours_preview_available?(pay_period) unless list),
            native_time_pay_available: (native_time_pay_available?(pay_period) unless list),
            payroll_intake_source_types: pay_period.company.payroll_intake_source_types,
            payroll_intake_adapters: pay_period.company.payroll_intake_descriptors.map do |descriptor|
              effective = PayrollIntake::EffectiveSettings.for(
                company: pay_period.company,
                pay_period: pay_period,
                source_type: descriptor.key
              )
              descriptor.serialize(
                required_sources: effective.required_sources,
                tips_default: effective.tips_default,
                overtime_mode: effective.overtime_mode,
                workweek_alignment: effective.workweek_alignment
              )
            end,
            intake_stale_at: pay_period.intake_stale_at,
            intake_stale_reason: pay_period.intake_stale_reason,
            intake_stale_session_id: pay_period.intake_stale_session_id,
            employee_count: agg[:count],
            total_gross: agg[:gross],
            total_net: agg[:net],
            total_employer_ss: agg[:employer_ss],
            total_employer_medicare: agg[:employer_medicare],
            calculated_at: pay_period.calculated_at,
            calculated_by_id: pay_period.calculated_by_id,
            approved_at: pay_period.approved_at,
            committed_at: pay_period.committed_at,
            committed_by_id: pay_period.committed_by_id,
            processed_at: pay_period.committed_at,
            processed_by_name: lifecycle.dig(:committed, :actor_name),
            lifecycle: lifecycle,
            ineligible_workers: list ? nil : PayrollRunEligibility.new(pay_period).payload,
            expected_entries: list ? nil : PayrollExpectedEntries.new(pay_period).payload,
            readiness_excluded_employees: list ? nil : PayrollReadinessPolicy.readiness_excluded_employees_for(pay_period),
            stale_calculation_employees: list ? nil : PayrollReadinessPolicy.stale_calculation_employees_for(pay_period),
            unverified_employee_changes: list ? nil : PayPeriodUnverifiedChanges.new(pay_period).payload,
            pay_date_corrections: pay_period_pay_date_corrections(pay_period).map { |log| pay_date_correction_json(log) },
            # CPR-71: correction fields
            correction_status:        pay_period.correction_status,
            voided_at:                pay_period.voided_at,
            voided_by_id:             pay_period.voided_by_id,
            voided_by_name:           pay_period.voided_by&.name,
            void_reason:              pay_period.void_reason,
            source_pay_period_id:     pay_period.source_pay_period_id,
            superseded_by_id:         pay_period.superseded_by_id,
            can_void:                        pay_period.can_void? && !impersonated_session? && StaffRolePolicy.allowed?(current_user, :break_glass),
            rollback_review_required: pay_period.rollback_review_required,
            rollback_review_id: (AdminOverrideService.rollback_review_id(pay_period)&.to_s unless list || impersonated_session?),
            can_retry_payroll_job: (!impersonated_session? && StaffRolePolicy.allowed?(current_user, :break_glass) unless list),
            can_create_correction_run:       pay_period.can_create_correction_run?,
            can_delete_draft_correction_run: pay_period.can_delete_draft_correction_run?,
            # Per-employee corrective paycheck (off-cycle supplemental period)
            cycle:                              pay_period.cycle,
            corrects_pay_period_id:             pay_period.corrects_pay_period_id,
            can_issue_corrective_paycheck:      pay_period.can_issue_corrective_paycheck?,
            supplemental_pay_periods_count:     (pay_period.regular_cycle? ? pay_period.supplemental_pay_periods.size : 0),
            created_at: pay_period.created_at,
            updated_at: pay_period.updated_at
          }

          unless action_name == "index"
            # Previews exist only for calculated or approved runs.
            last_preview = if pay_period.status.in?(%w[calculated approved])
              AuditLog.where(company_id: pay_period.company_id, action: "checks#preview_pdf",
                record_type: "PayPeriod", record_id: pay_period.id).newest_first.first
            end
            json[:admin_rollback] = admin_rollback_recorded?(pay_period)
            json[:last_preview_download] = last_preview && {
              revision: last_preview.metadata["revision"], downloaded_at: last_preview.created_at.iso8601
            }
            json[:client_raises_waiting] = pay_period.committed? || pay_period.voided? ? [] : client_raises_waiting(pay_period)
            json[:client_file_link_error] = pay_period.client_file_link_error if pay_period.approved?
            json[:outstanding_file_requests] = (pay_period.approved? ? pay_period.outstanding_client_file_requests : []).map do |request|
              { id: request.id, title: request.title, status: request.status, status_label: request.status_label, lock_version: request.lock_version }
            end
            json[:client_payroll_approval_required] = pay_period.client_payroll_approval_required?
            json[:can_record_client_approval] = !impersonated_session? && StaffRolePolicy.allowed?(current_user, :override_client_approval)
            json[:can_override_client_approval] = json[:can_record_client_approval]
            reviews = pay_period.payroll_review_packages.summary
              .includes(:generated_by, :approved_by, :approval_recorded_by, :changes_requested_by, :change_request_withdrawn_by)
              .order(revision: :desc)
            # Fetch only current/shared rows in one query, preserving the detail
            # query budget even when there is no current review.
            reviews = reviews.current.or(reviews.shared_history).to_a
            json[:supplemental_withholding] = supplemental_withholding_json(pay_period) if SupplementalWithholding.applies_to_run?(pay_period)
            json[:payroll_review] = PayrollReview::PackagePresenter.call(reviews.find { |package| !package.superseded? })
            json[:payroll_review_history] = reviews.select { |package| package.sent_for_client_approval_at || package.changes_requested_at }
              .map { |package| PayrollReview::PackagePresenter.call(package, include_source_manifest: false) }
          end

          # Mutation responses replace the browser's current period too. Retain
          # source capabilities/history there without adding queries to the list.
          json[:time_tracking] = PayPeriodTimeTrackingSummary.call(pay_period) unless action_name == "index"

          if include_items
            confirmed_workweek = PayPeriodConfirmedWorkweekAdoptionService.candidate_for(pay_period)
            json[:confirmed_workweek_adoption] = {
              available: confirmed_workweek.present?,
              workweek: confirmed_workweek && {
                id: confirmed_workweek.id,
                starts_on_weekday: confirmed_workweek.starts_on_weekday,
                starts_at_minutes: confirmed_workweek.starts_at_minutes,
                timezone: confirmed_workweek.timezone,
                effective_on: confirmed_workweek.effective_on,
                confirmed_at: confirmed_workweek.confirmed_at
              }
            }
          end

          unless list
            exclusions = pay_period.pay_period_excluded_employees.joins(:employee)
              .pluck(:employee_id, :reason, "employees.first_name", "employees.middle_name", "employees.last_name")
            json[:excluded_employee_ids] = exclusions.map(&:first)
            json[:excluded_employees] = exclusions.map do |employee_id, reason, first_name, middle_name, last_name|
              { employee_id: employee_id, name: [ first_name, middle_name, last_name ].compact_blank.join(" "), reason: reason }
            end
          end

          json[:wage_warnings] = nil
          if include_items
            print_activity = PayrollPaymentMethodEligibility.print_activity_for_period(pay_period)
            # The detail read already has the item and disposition rows. Reuse
            # them for both the reportable rows and the advisory warning checks.
            all_items = pay_period.payroll_items.to_a
            items = if action_name == "show"
              all_items.reject(&:legacy_disposition)
            else
              pay_period.payroll_items.reportable.to_a
            end
            # Without an order, Postgres can list the same people differently after any of their rows is saved.
            items = items.sort_by(&:id)
            ActiveRecord::Associations::Preloader.new(records: all_items + items, associations: { employee: :department }).call
            ActiveRecord::Associations::Preloader.new(records: items, associations: [
              :check_events, :check_reconciliation_events, :payroll_item_field_entries,
              :payroll_item_earnings, :payroll_item_deductions, :direct_deposit_payment_confirmation,
              :financial_correction_origin_item, :correction_for_payroll_item, :time_tracking_entry_allocations
            ]).call
            if pay_period.status.in?(%w[draft calculated approved])
              ActiveRecord::Associations::Preloader.new(
                records: items.filter_map(&:employee),
                associations: %i[employee_compensation_changes employee_wage_rates employee_wage_rate_versions]
              ).call
            end
            json[:wage_warnings] = wage_warnings_for(pay_period)
            payment_lookup = PayrollPaymentEligibilityLookup.new(items)
            statement_ytd.prime(items)
            json[:payroll_items] = items.map do |item|
              payroll_item_json(item, pay_period: pay_period, print_activity: print_activity, payment_lookup: payment_lookup)
            end
            json[:pay_changes_after_period] = json[:payroll_items].filter_map do |item|
              change = item.dig(:pay_rate_explanation, :next_change)
              change&.merge(employee_id: item[:employee_id], employee_name: item[:employee_name])
            end
            json[:default_employee_ids] = PayPeriodDefaultRoster.new(pay_period).employee_ids(excluded_employee_ids: json[:excluded_employee_ids])
            # Shown before Approve so a new hire's missing documents aren't a surprise.
            json[:new_hire_document_gaps] = if pay_period.status.in?(%w[draft calculated approved]) && pay_period.correction_status != "voided"
              EmployeeDocumentReadiness.gaps_by_employee(employees: Employee.where(company_id: pay_period.company_id,
                id: items.map(&:employee_id) | json[:default_employee_ids], document_readiness_required: true).order(:last_name, :first_name, :id))
            else
              []
            end
          elsif !list
            json[:wage_warnings] = wage_warnings_for(pay_period)
          end
          json.merge!(PayPeriodWorksheetDrafts.json(pay_period, firm_ops_on: module_switch_on?(pay_period.company, ModuleSwitch::FIRM_OPS_KEY))) unless list

          json
        end

        def supplemental_withholding_json(pay_period)
          method_run = SupplementalWithholding.method_run?(pay_period)
          resolution = if method_run
            SupplementalWithholding.method_resolution(pay_period)
          elsif SupplementalWithholding.effective_purpose(pay_period) == "off_cycle_tips"
            { "method" => "aggregate", "source" => "tips_rule", "source_label" => "Tips are combined with regular pay" }
          else
            { "method" => "aggregate", "source" => "back_pay_rule", "source_label" => "Back pay always uses aggregate" }
          end
          {
            run_purpose: SupplementalWithholding.effective_purpose(pay_period),
            method_choice: method_run,
            resolution: resolution,
            flat_rate: AnnualTaxConfig.for_year(pay_period.pay_date.year)&.supplemental_flat_rate&.to_s,
            editable: method_run && pay_period.can_edit? && (pay_period.draft? || pay_period.calculated?),
            guam_confirmation: SupplementalWithholding.guam_confirmation_note
          }
        end

        def supplemental_withholding_item_json(item)
          snapshot = SupplementalWithholding.snapshot_for(item)
          return unless snapshot

          lines = SupplementalWithholding.explanation(snapshot, override: item.withholding_tax_override)
          if item.correction_entry?
            # A corrective paycheck carries the corrected paycheck's full
            # calculation but withholds only the difference.
            difference = ActiveSupport::NumberHelper.number_to_currency(item.withholding_tax.to_d)
            lines = [ "Corrected paycheck in full (this correction withholds the difference, #{difference}):", *lines ]
          end
          {
            method_used: snapshot["method_used"],
            requested_method: snapshot["requested_method"],
            warning: snapshot["warning"],
            withholding: snapshot["withholding"],
            mandatory_withholding: snapshot["mandatory_withholding"],
            correction_entry: item.correction_entry?,
            lines: lines
          }
        end

        def document_block_json(error)
          return {} unless error.is_a?(PayPeriodLifecycleService::DocumentsBlockedError) && error.employees.any?

          { code: "new_hire_documents_required", blocked_employees: error.employees }
        end

        def authorized_client_approvers
          User.active.client.where(organization_id: @pay_period.company.organization_id).order(:name, :id).select do |user|
            user.can_access_company?(@pay_period.company_id)
          end.map { |user| { id: user.id, name: user.name, email: user.email } }
        end

        def authorized_client_approver!(id)
          user = User.active.client.where(organization_id: @pay_period.company.organization_id).find(id)
          raise ActiveRecord::RecordNotFound, "The selected client approver is not assigned to this client." unless user.can_access_company?(@pay_period.company_id)

          user
        end

        def payroll_item_json(item, pay_period:, print_activity: nil, payment_lookup: nil)
          {
            id: item.id,
            payroll_included: item.payroll_included?,
            # Regular and overtime hours came from certified hours (CALCULATION_DESIGN.md §1.4).
            certified_hours: item.certified_calculated_at.present?,
            employee_id: item.employee_id,
            employee_first_name: item.employee&.first_name,
            employee_last_name: item.employee&.last_name,
            employee_name: item.employee_full_name,
            employment_type: item.employment_type,
            contractor_pay_type: item.employee&.contractor_pay_type,
            pay_rate: item.pay_rate,
            pay_rate_explanation: PayrollCompensationImpact.explanation(item, period: pay_period),
            salary_override: item.salary_override,
            period_pay_evidence: item.custom_columns_data.to_h["period_pay_evidence"],
            non_taxable_pay: item.non_taxable_pay,
            hours_worked: item.hours_worked,
            scheduled_hours: item.scheduled_hours,
            overtime_hours: item.overtime_hours,
            holiday_hours: item.holiday_hours,
            pto_hours: item.pto_hours,
            timekeeping_source: item.timekeeping_source,
            correction_pay_basis_hold: PayrollCorrectionPayBasisGuard.hold_reason(item) || TimeTracking::SourceEarningsConservation.hold_reason(item, employee: item.employee),
            timekeeping_context_snapshot: item.timekeeping_context_snapshot,
            bonus: item.bonus,
            bonus_source: item.bonus_source,
            imported_bonus: item.imported_bonus,
            reported_tips: item.reported_tips,
            tips_paid_out: item.tips_paid_out,
            cash_tips_reported: item.cash_tips_reported,
            service_charge_wages: item.service_charge_wages,
            qualified_overtime_compensation: item.qualified_overtime_compensation,
            additional_withholding: item.additional_withholding,
            additional_withholding_override: item.additional_withholding_override,
            withholding_tax_adjustment: item.withholding_tax_adjustment,
            withholding_tax_override: item.withholding_tax_override,
            gross_pay: item.gross_pay,
            withholding_tax: item.withholding_tax,
            supplemental_withholding: supplemental_withholding_item_json(item),
            social_security_tax: item.social_security_tax,
            medicare_tax: item.medicare_tax,
            additional_medicare_tax: item.additional_medicare_tax,
            fit_taxable_wages: item.fit_taxable_wages,
            social_security_taxable_wages: item.social_security_taxable_wages,
            social_security_taxable_tips: item.social_security_taxable_tips,
            medicare_taxable_wages: item.medicare_taxable_wages,
            additional_medicare_taxable_wages: item.additional_medicare_taxable_wages,
            annual_tax_config_id: item.annual_tax_config_id,
            tax_rule_snapshot: item.tax_rule_snapshot,
            retirement_rule_snapshot: item.retirement_rule_snapshot,
            state_withheld: payroll_item_state_withheld(item),
            retirement_payment: item.retirement_payment,
            roth_retirement_payment: item.roth_retirement_payment,
            loan_payment: item.loan_payment,
            insurance_payment: item.insurance_payment,
            custom_deductions: item.custom_deductions || [],
            payroll_adjustments: item.payroll_adjustments || [],
            payroll_field_entries: item.payroll_item_field_entries.map { |entry| payroll_field_entry_json(entry) },
            payroll_adjustment_totals: {
              taxable_additions: item.taxable_payroll_adjustments_total,
              non_taxable_additions: item.non_taxable_payroll_adjustments_total,
              pre_tax_deductions: item.pre_tax_payroll_adjustments_total,
              post_tax_deductions: item.post_tax_payroll_adjustments_total
            },
            total_deductions: item.total_deductions,
            net_pay: item.net_pay,
            employer_social_security_tax: item.employer_social_security_tax,
            employer_medicare_tax: item.employer_medicare_tax,
            employer_retirement_match: item.employer_retirement_match,
            employer_roth_retirement_match: item.employer_roth_retirement_match,
            department_id: item.employee&.department_id,
            department_name: item.employee&.department&.name,
            custom_earnings: item.custom_earnings || [],
            draft_earning_sources: {
              custom_earnings: item.custom_columns_data.to_h[PayrollItem::CUSTOM_EARNINGS_SOURCE_KEY],
              payroll_adjustments: item.custom_columns_data.to_h[PayrollItem::PAYROLL_ADJUSTMENTS_SOURCE_KEY],
              payroll_adjustments_overridden: item.payroll_adjustments_overridden?
            },
            check_number: item.check_number,
            payment_delivery_method: item.payment_delivery_method,
            effective_payment_delivery_method: item.effective_payment_delivery_method,
            earnings_statement_eligible: EarningsStatementEligibility.printable?(item),
            employee_payment_delivery_method: item.employee&.payment_delivery_method,
            payment_method_change: PayrollPaymentMethodEligibility.new(item, print_activity: print_activity, lookup: payment_lookup).call,
            check_printed_at: item.check_printed_at,
            check_prepared_at: item.check_prepared_at,
            check_print_count: item.check_print_count,
            check_status: item.check_status,
            loan_deduction: item.loan_deduction,
            requested_loan_deduction: item.requested_loan_deduction,
            named_loan_payments: item.named_loan_payments.transform_values { |amount| amount.to_d.to_f },
            tip_pool: item.tip_pool,
            hours_source_label: HoursSources::Write.label_for(HoursSources::Write.source_for(item)),
            import_source: item.import_source,
            time_tracking_provenance: time_tracking_provenance_json(item),
            # A deposit has no check to void, so a voided payroll's deposits
            # say so here; otherwise they would still look ready to send.
            voided: item.voided || (pay_period.voided? && item.effective_payment_delivery_method == "direct_deposit"),
            voided_at: item.voided_at,
            void_reason: item.void_reason,
            reprint_of_check_number: item.reprint_of_check_number,
            # The YTD the paycheck's statement prints, not the calculation snapshot.
            ytd_gross: statement_ytd.call(item).gross,
            ytd_net: statement_ytd.call(item).net,
            # check_date is the item's own override (nil uses the run's pay
            # date), as the edit form saves it. effective_check_date is the
            # date the check and its stub print.
            check_date: item.check_date,
            effective_check_date: (item.check_date || item.pay_period.pay_date)&.iso8601,
            wage_rate_hours: item.wage_rate_hours,
            client_paid_time_off: PayrollIntake::TimeOffJobs.for_worksheet(item)
          }
        end

        def statement_ytd
          @statement_ytd ||= StatementYtdFigures.new
        end

        def time_tracking_provenance_json(item)
          allocations = item.time_tracking_entry_allocations.to_a
          return nil if allocations.empty?

          {
            source: "aire_services",
            entry_count: allocations.map(&:source_time_entry_id).uniq.size,
            allocation_count: allocations.size,
            total_hours: allocations.sum(&:total_hours).to_d.round(2).to_f,
            carryover_hours: allocations.select { |row| row.source_kind == "carryover" }.sum(&:total_hours).to_d.round(2).to_f,
            original_work_dates: allocations.map(&:original_work_date).uniq.sort.map(&:iso8601)
          }
        end

        def payroll_field_entry_json(entry)
          {
            id: entry.id,
            payroll_item_id: entry.payroll_item_id,
            payroll_field_definition_id: entry.payroll_field_definition_id,
            label: entry.label,
            kind: entry.kind,
            tax_treatment: entry.tax_treatment,
            category: entry.category,
            reporting_group: entry.reporting_group,
            amount: entry.amount.to_f,
            source: entry.source,
            employee_paid: entry.employee_paid,
            employer_paid: entry.employer_paid,
            active: entry.active,
            notes: entry.notes,
            metadata: entry.metadata
          }
        end

        def payroll_item_state_withheld(item)
          return item.state_withheld if item.respond_to?(:state_withheld)

          item.custom_columns_data.is_a?(Hash) ? item.custom_columns_data["state_withheld"] : nil
        end

        def submitted_payroll_employee_ids
          keyed_ids = %i[salary_overrides bonuses tips tips_paid_out loan_deductions custom_earnings custom_deductions payroll_adjustments].flat_map do |key|
            params[key].respond_to?(:keys) ? params[key].keys : []
          end

          hours_params = if params[:hours].respond_to?(:to_unsafe_h)
            params[:hours].to_unsafe_h
          elsif params[:hours].respond_to?(:to_h)
            params[:hours].to_h
          else
            {}
          end

          hours_ids = if hours_params.respond_to?(:each)
            hours_params.each_with_object([]) do |(employee_id, entry), ids|
              data = entry.respond_to?(:to_unsafe_h) ? entry.to_unsafe_h : entry.to_h
              wage_rates = data[:wage_rates] || data["wage_rates"]
              has_wage_rate_hours = Array(wage_rates).any? do |rate|
                %w[regular_hours overtime_hours holiday_hours pto_hours].any? { |field| rate[field].to_f.positive? }
              end
              has_basic_hours = %w[regular overtime holiday pto].any? { |field| data[field].to_f.positive? }
              ids << employee_id if has_wage_rate_hours || has_basic_hours
            end
          else
            []
          end

          named_ids = if params[:named_loan_payments].respond_to?(:to_unsafe_h)
            params[:named_loan_payments].to_unsafe_h.filter_map do |employee_id, inputs|
              employee_id if inputs.is_a?(Hash) && inputs.values.any? { |input| input.is_a?(Hash) && input["mode"] == "override" && input["amount"].to_f.positive? }
            end
          else
            []
          end
          (keyed_ids + hours_ids + named_ids).map(&:to_i).select(&:positive?).uniq
        end

        def normalize_custom_earnings(entries)
          Array(entries).filter_map do |entry|
            data = entry.respond_to?(:to_unsafe_h) ? entry.to_unsafe_h : entry.to_h
            label = data["label"].to_s.strip
            amount = BigDecimal(data["amount"].to_s)
            next if label.blank? || amount <= 0 || !amount.finite?

            { "label" => label, "amount" => amount.round(2).to_f }
          rescue ArgumentError, FloatDomainError
            nil
          end
        end

        BIGINT_MAX = (2**63) - 1

        # discard_certified_hours' worker ids, read from the original JSON body:
        # Rails drops null list elements from params before the action sees them,
        # so [123, null] would otherwise reach the delete as [123]. Every element
        # must be a positive id in bigint range (an integer, or digits only), each
        # once; anything else returns nil so nothing is deleted (review rounds 2
        # and 3, GPT).
        def requested_employee_ids
          return unless request.media_type == "application/json"

          body = JSON.parse(request.raw_post.presence || "{}")
          raw = body.is_a?(Hash) ? body["employee_ids"] : nil
          return unless raw.is_a?(Array) && raw.any?

          ids = raw.map { |value| strict_employee_id(value) }
          ids if ids.none?(&:nil?) && ids.uniq.size == ids.size
        rescue JSON::ParserError
          nil
        end

        # A positive whole-number id in bigint range (an integer, or digits only), else nil.
        def strict_employee_id(value)
          id = case value
          when Integer then value
          when String then Integer(value, 10) if value.match?(/\A[1-9][0-9]*\z/)
          end
          id if id&.between?(1, BIGINT_MAX)
        end

        # An early refusal (docs/certified-payroll/CALCULATION_DESIGN.md §5.6):
        # new dates may not strand a certified entry or break a covered
        # layer's weekly-pay rule. FinalGate F2 blocks approval anyway.
        def refuse_stranded_certified_hours!
          entries = CertifiedPayrollTimeEntry.where(company_id: @pay_period.company_id, pay_period_id: @pay_period.id).in_day_order.includes(:project).to_a
          problem = ::CertifiedPayroll::FinalGate.period_problem(entries, start_date: @pay_period.start_date, end_date: @pay_period.end_date)
          raise ::CertifiedPayroll::CalculationError, problem if problem
        end

        # Hours typed on the worksheet that no paycheck in this period could hold
        # (PayrollHoursLimit, the rule the paycheck windows use). The employee's
        # row is refused before anything is saved; hours no higher than the
        # paycheck already has are never refused.
        def refuse_too_many_hours!(payroll_item, hours_data, wage_rate_hours)
          entered, already = worksheet_hours_for_limit(payroll_item, hours_data, wage_rate_hours)
          message = PayrollHoursLimit.message(entered, already, @pay_period.start_date, @pay_period.end_date)
          raise ArgumentError, message if message
        end

        # High but possible hours (PayrollHoursLimit.question) are paid only
        # when the request confirms exactly the hours that will be paid for this
        # person, with the paycheck's saved hours for any it doesn't send. A page
        # opened before this check sends no confirmation, so it is told to
        # reload: it may have cut what was typed down (400 became 200).
        def refuse_unconfirmed_high_hours!(payroll_item, hours_data, wage_rate_hours, confirmation)
          entered, already = worksheet_hours_for_limit(payroll_item, hours_data, wage_rate_hours)
          beside = PayrollIntake::TimeOffJobs.question(payroll_item, entries: wage_rate_hours,
            worked: PayrollHoursLimit.total(entered, PayrollHoursLimit::WORKED_FIELDS), pto: entered["pto_hours"])
          question = [ PayrollHoursLimit.question(entered, already, @pay_period.start_date, @pay_period.end_date), beside ].compact.join(" ").presence
          paid = wage_rate_hours.present? ? hours_data : { "regular" => entered["hours_worked"], "overtime" => entered["overtime_hours"], "holiday" => entered["holiday_hours"] }
          return if question.nil? || PayrollHoursLimit.confirmed?(confirmation, paid, time_off: (PayrollHoursLimit.number(entered["pto_hours"]) if beside))

          raise ArgumentError, "#{question} Reload this page, then check the hours. Nothing was calculated for this person."
        end

        # The hours a worksheet row would pay, and the hours its paycheck has.
        def worksheet_hours_for_limit(payroll_item, hours_data, wage_rate_hours)
          saved = PayrollHoursLimit.hours_of(payroll_item)
          entered = if wage_rate_hours.present?
            PayrollHoursLimit.across_entries(wage_rate_hours)
          else
            typed = { "hours_worked" => :regular, "overtime_hours" => :overtime, "holiday_hours" => :holiday, "pto_hours" => :pto }
              .filter_map { |field, key| [ field, hours_data[key] ] if hours_data[key] }.to_h
            saved.merge(typed)
          end
          already = wage_rate_hours.present? && payroll_item.wage_rate_hours.any? ? PayrollHoursLimit.across_entries(payroll_item.wage_rate_hours) : saved
          [ entered, already ]
        end

        def apply_wage_rate_hours(payroll_item, wage_rate_hours, employee)
          unless employee.payroll_compensation_on(@pay_period.end_date).hourly_pay_basis? || payroll_item.timekeeping_source == "correction_reference"
            raise ArgumentError, "This employee now uses salary or flat-fee pay. Reload the worksheet and review the current pay setup before calculating; hourly rate entries were not applied."
          end
          payroll_item.wage_rate_hours = PayrollWageRateInput.normalize(payroll_item: payroll_item, entries: wage_rate_hours)
          entries = payroll_item.wage_rate_hours

          # A certified paycheck's scalar hours come from certified lines (CALCULATION_DESIGN.md §1.4 step 2).
          unless payroll_item.certified_calculated_at.present?
            payroll_item.hours_worked = entries.sum { |entry| entry["regular_hours"].to_f }
            payroll_item.overtime_hours = entries.sum { |entry| entry["overtime_hours"].to_f }
          end
          payroll_item.holiday_hours = entries.sum { |entry| entry["holiday_hours"].to_f }
          payroll_item.pto_hours = entries.sum { |entry| entry["pto_hours"].to_f }

          primary_entry = entries.find { |entry| entry["is_primary"] } || entries.first
          unless payroll_item.timekeeping_source == "correction_reference"
            payroll_item.pay_rate = primary_entry ? primary_entry["rate"].to_f : employee.payroll_rate_on(@pay_period.end_date)
          end
        end

        # Open payroll pays the rate in effect on the pay period end date (M3-4).
        # The basis the row was worked out with (saved on it by the
        # calculator) against the employee's basis on the period's last day.
        # A row without that record can't be shown unchanged, so it counts as
        # changed.
        def usual_pay_basis_saved?(item)
          saved = item.calculation_context_snapshot.to_h["employee"]
          saved.is_a?(Hash) && EmployeeCompensationChangeService::BASIS_ATTRIBUTES.all? { |field| saved.key?(field) }
        end

        def usual_pay_basis_changed?(item)
          return true unless item.employee && usual_pay_basis_saved?(item)

          saved = item.calculation_context_snapshot["employee"]
          # Read as the calculator reads it (PayrollCalculator#employee_value):
          # a correction reference row uses the employee's own fields.
          current = if item.timekeeping_source == "correction_reference"
            item.employee
          else
            item.employee.payroll_compensation_on(@pay_period.end_date)
          end
          EmployeeCompensationChangeService::BASIS_ATTRIBUTES.any? do |field|
            saved[field].presence != current.public_send(field).presence
          end
        end

        # refresh_setup keeps every saved rate; add_usual_pay keeps the rates
        # of the people already in the run.
        def preserve_entered_rates?(employee)
          @preserve_entered_pay_rates == true || @preserve_rates_for_employee_ids&.include?(employee.id) == true
        end

        def sync_pay_rate_from_employee(payroll_item, employee)
          return unless PayrollCompensationImpact.applies_to?(payroll_item)

          if employee.payroll_compensation_on(@pay_period.end_date).hourly_pay_basis?
            if payroll_item.wage_rate_hours.present?
              PayrollWageRateInput.reprice_saved!(payroll_item)
              return
            end
          else
            payroll_item.clear_wage_rate_hours!
          end

          payroll_item.pay_rate = employee.default_payroll_rate_on(@pay_period.end_date)
        end

        # Compact summary of a corrective payroll_item — shipped back to the
        # frontend after issuing a correction so the UI can show the new
        # check number / net amount immediately.
        def payroll_item_summary_json(item)
          {
            id:                              item.id,
            employee_id:                     item.employee_id,
            employee_name:                   item.employee_full_name,
            pay_period_id:                   item.pay_period_id,
            correction_for_payroll_item_id:  item.correction_for_payroll_item_id,
            correction_reason:               item.correction_reason,
            gross_pay:                       item.gross_pay,
            withholding_tax:                 item.withholding_tax,
            social_security_tax:             item.social_security_tax,
            medicare_tax:                    item.medicare_tax,
            employer_social_security_tax:    item.employer_social_security_tax,
            employer_medicare_tax:           item.employer_medicare_tax,
            net_pay:                         item.net_pay,
            check_number:                    item.check_number,
            check_status:                    item.check_status
          }
        end

        # Compact summary of a supplemental pay period for the
        # "Linked Corrections" UI section on the original period's page.
        def supplemental_summary_json(supplemental)
          items = supplemental.payroll_items
          {
            id:                supplemental.id,
            pay_date:          supplemental.pay_date,
            committed_at:      supplemental.committed_at,
            status:            supplemental.status,
            cycle:             supplemental.cycle,
            notes:             supplemental.notes,
            payroll_items: items.map do |item|
              {
                id:                              item.id,
                employee_id:                     item.employee_id,
                employee_name:                   item.employee_full_name,
                correction_for_payroll_item_id:  item.correction_for_payroll_item_id,
                correction_reason:               item.correction_reason,
                gross_pay:                       item.gross_pay,
                withholding_tax:                 item.withholding_tax,
                social_security_tax:             item.social_security_tax,
                medicare_tax:                    item.medicare_tax,
                net_pay:                         item.net_pay,
                check_number:                    item.check_number,
                check_status:                    item.check_status
              }
            end,
            totals: {
              gross_delta: items.sum { |i| i.gross_pay.to_f },
              fit_delta:   items.sum { |i| i.withholding_tax.to_f },
              ss_delta:    items.sum { |i| i.social_security_tax.to_f },
              med_delta:   items.sum { |i| i.medicare_tax.to_f },
              net_delta:   items.sum { |i| i.net_pay.to_f }
            }
          }
        end

        def preload_pay_period_audit_logs!(pay_periods)
          @pay_period_audit_logs_by_record_id =
            if pay_periods.empty?
              {}
            else
              AuditLog
                .where(
                  company_id: current_company_id,
                  record_type: "pay_periods",
                  record_id: pay_periods.map(&:id)
                )
                .includes(:user)
                .order(:created_at)
                .group_by { |log| log.record_id.to_i }
            end
        end

        def preload_pay_period_pay_date_corrections!(pay_periods)
          @pay_period_pay_date_corrections_by_record_id =
            if pay_periods.empty?
              {}
            else
              AuditLog
                .where(
                  company_id: current_company_id,
                  record_type: "PayPeriod",
                  action: "correct_committed_pay_date",
                  record_id: pay_periods.map(&:id)
                )
                .includes(:user)
                .order(:created_at)
                .group_by { |log| log.record_id.to_i }
            end
        end

        def preload_pay_period_created_users!(pay_periods)
          user_ids = pay_periods.filter_map(&:created_by_id).uniq
          @pay_period_created_user_names_by_id = visible_user_names_for_pay_periods(user_ids)
        end

        def pay_period_audit_logs(pay_period)
          @pay_period_audit_logs_by_record_id ||= {}
          @pay_period_audit_logs_by_record_id.fetch(pay_period.id) do
            @pay_period_audit_logs_by_record_id[pay_period.id] =
              AuditLog
                .where(
                  company_id: pay_period.company_id,
                  record_type: "pay_periods",
                  record_id: pay_period.id
                )
                .includes(:user)
                .order(:created_at)
                .to_a
          end
        end

        def pay_period_pay_date_corrections(pay_period)
          @pay_period_pay_date_corrections_by_record_id ||= {}
          @pay_period_pay_date_corrections_by_record_id.fetch(pay_period.id) do
            @pay_period_pay_date_corrections_by_record_id[pay_period.id] =
              AuditLog
                .where(
                  company_id: pay_period.company_id,
                  record_type: "PayPeriod",
                  action: "correct_committed_pay_date",
                  record_id: pay_period.id
                )
                .includes(:user)
                .order(:created_at)
                .to_a
          end
        end

        def pay_date_correction_json(log)
          metadata = log.metadata || {}

          {
            id: log.id,
            old_pay_date: metadata["old_pay_date"],
            new_pay_date: metadata["new_pay_date"],
            reason: metadata["reason"],
            payroll_items_updated: metadata["payroll_items_updated"],
            non_employee_checks_updated: metadata["non_employee_checks_updated"],
            corrected_at: log.created_at,
            corrected_by_name: log.user&.name || log.actor_name
          }
        end

        def pay_period_lifecycle_summary(pay_period)
          logs = pay_period_audit_logs(pay_period)

          {
            created: lifecycle_event_json(
              timestamp: pay_period.created_at,
              actor_name: historical_user_name(pay_period.created_by_id)
            ),
            calculated: lifecycle_event_from_saved_or_log(
              pay_period,
              logs,
              "pay_periods#run_payroll",
              timestamp: pay_period.calculated_at,
              user_id: pay_period.calculated_by_id
            ),
            approved: lifecycle_event_from_saved_or_log(
              pay_period,
              logs,
              "pay_periods#approve",
              timestamp: pay_period.approved_at,
              user_id: pay_period.approved_by_id
            ),
            unapproved: lifecycle_event_from_saved_or_log(
              pay_period,
              logs,
              "pay_periods#unapprove",
              timestamp: pay_period.unapproved_at,
              user_id: pay_period.unapproved_by_id
            ),
            committed: lifecycle_event_from_saved_or_log(
              pay_period,
              logs,
              "pay_periods#commit",
              timestamp: pay_period.committed_at,
              user_id: pay_period.committed_by_id
            )
          }.compact
        end

        def lifecycle_event_from_log(logs, action, fallback_timestamp: nil)
          log = completed_lifecycle_logs(logs, action).last
          return lifecycle_event_json(timestamp: fallback_timestamp) unless log

          lifecycle_event_json(
            timestamp: log.created_at,
            actor_name: log.user ? log.user.name : log.actor_name
          )
        end

        # count says how many times it happened (approve, unapprove, approve
        # again), while timestamp and actor describe the latest time.
        def lifecycle_event_from_saved_or_log(pay_period, logs, action, timestamp:, user_id: nil)
          log_event = lifecycle_event_from_log(logs, action)
          count = completed_lifecycle_logs(logs, action).size
          event = lifecycle_event_json(
            timestamp: timestamp,
            actor_name: historical_user_name(user_id) || log_event[:actor_name]
          )
          (timestamp.present? ? event : log_event).merge(count: count)
        end

        # A calculation that returned employee errors stays in the Activity
        # feed but is not a milestone.
        def completed_lifecycle_logs(logs, action)
          logs.select do |entry|
            entry.action == action && entry.metadata&.dig("business_summary", "outcome") != "partial"
          end
        end

        def lifecycle_event_json(timestamp:, actor_name: nil)
          {
            timestamp: timestamp,
            actor_name: actor_name
          }
        end

        def historical_user_name(user_id)
          return nil if user_id.blank?

          @pay_period_created_user_names_by_id ||= {}
          @pay_period_created_user_names_by_id.fetch(user_id) do
            @pay_period_created_user_names_by_id[user_id] =
              visible_user_names_for_pay_periods([ user_id ])[user_id]
          end
        end

        def visible_user_names_for_pay_periods(user_ids)
          return {} if user_ids.empty?

          User.left_outer_joins(:company_assignments)
              .where(id: user_ids)
              .where(
                "(users.organization_id = :organization_id AND users.role IN (:admin_roles)) OR users.company_id = :company_id OR company_assignments.company_id = :company_id",
                company_id: current_company_id,
                organization_id: current_user&.organization_id,
                admin_roles: User.roles.values_at("admin", "org_admin", "super_admin").compact
              )
              .distinct
              .pluck("users.id", "users.name")
              .to_h
        end

        def correction_event_json(event)
          {
            id:                       event.id,
            action_type:              event.action_type,
            pay_period_id:            event.pay_period_id,
            resulting_pay_period_id:  event.resulting_pay_period_id,
            actor_id:                 event.actor_id,
            actor_name:               event.actor_name,
            reason:                   event.reason,
            financial_snapshot:       event.financial_snapshot,
            metadata:                 event.metadata,
            created_at:               event.created_at
          }
        end

        def pay_period_correction_summary_json(pay_period)
          {
            id:                pay_period.id,
            period_description: pay_period.period_description,
            status:            pay_period.status,
            correction_status: pay_period.correction_status,
            voided_at:         pay_period.voided_at,
            void_reason:       pay_period.void_reason,
            source_pay_period_id: pay_period.source_pay_period_id,
            superseded_by_id:     pay_period.superseded_by_id
          }
        end

        def parse_iso_date_param(value)
          return nil if value.blank?

          Date.strptime(value.to_s, "%Y-%m-%d")
        end

        # Precompute pre-period YTD totals for all employees in one grouped query
        # and cache the results on the Employee instances so PayrollCalculator
        # can reuse them during run_payroll without N per-employee aggregate reads.
        def preload_ytd_caches!(employees, pay_period)
          history_errors = {}
          return history_errors if employees.empty?

          year = pay_period.pay_date.year
          eids = employees.map(&:id)

          committed_period_ids = PayPeriod.reportable_for_company(pay_period.company)
                                          .where(pay_date: Date.new(year, 1, 1)..Date.new(year, 12, 31))
                                          .where("(pay_date < ?) OR (pay_date = ? AND id < ?)",
                                                 pay_period.pay_date, pay_period.pay_date, pay_period.id)
                                          .pluck(:id)

          if committed_period_ids.any?
            aggregate_columns = Employee.ytd_aggregate_columns_for_year(year)
            rows = PayrollItem.where(employee_id: eids, pay_period_id: committed_period_ids)
                              .financially_reportable
                              .group(:employee_id)
                              .pluck(
                                :employee_id,
                                *aggregate_columns.values.map { |sql| Arel.sql(sql) }
                              )
            ytd_map = rows.each_with_object({}) do |(employee_id, *values), map|
              map[employee_id] = aggregate_columns.keys.zip(values.map(&:to_f)).to_h
            end
            retirement_scope = PayrollItem.where(employee_id: eids, pay_period_id: committed_period_ids).financially_reportable
            retirement_totals = begin
              PayrollRetirementTotals.for_scope_by_employee(retirement_scope)
            rescue *PayrollCalculationHistory::ERRORS
              # Keep the fast batch path for healthy history. On a known hold,
              # isolate strict reads by employee; never cache partial totals.
              employees.each_with_object({}) do |employee, totals|
                totals.merge!(PayrollRetirementTotals.for_scope_by_employee(retirement_scope.where(employee_id: employee.id)))
              rescue *PayrollCalculationHistory::ERRORS => e
                history_errors[employee.id] = PayrollCalculationHistory.message(e)
              end
            end
            retirement_totals.each { |employee_id, totals| ytd_map.fetch(employee_id).merge!(totals) }
          else
            ytd_map = {}
          end

          historical_ytd_rows = HistoricalEmployeeYtdBalance
                               .joins(:historical_ytd_bridge)
                               .where(
                                 employee_id: eids,
                                 tax_year: year,
                                 historical_ytd_bridges: { status: "applied" }
                               )
                               .order(
                                 through_pay_date: :desc,
                                 "historical_ytd_bridges.applied_at" => :desc,
                                 "historical_ytd_bridges.id" => :desc,
                                 id: :desc
                               )
          historical_ytd_map = historical_ytd_rows.each_with_object({}) do |balance, map|
            map[balance.employee_id] ||= balance
          end

          employees.each do |emp|
            next if history_errors[emp.id]

            data = ytd_map[emp.id] || Employee::YTD_AGGREGATE_COLUMNS.keys.index_with { 0.0 }
            data = emp.merge_historical_ytd(
              data,
              year,
              historical_balance: historical_ytd_map[emp.id],
              preloaded: true
            )
            emp.cache_ytd_values!(
              year: year,
              as_of_pay_date: pay_period.pay_date,
              before_pay_period_id: pay_period.id,
              totals: data
            )
          end
          history_errors
        end
      end
    end
  end
end
