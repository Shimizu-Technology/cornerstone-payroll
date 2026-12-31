# frozen_string_literal: true

module Api
  module V1
    module Admin
      class PayrollItemsController < BaseController
        before_action :set_pay_period
        before_action :set_payroll_item, only: [ :show, :update, :destroy, :recalculate, :update_payment_method, :reset_certified_pay ]
        around_action :with_financial_pay_period_lock, only: [ :create, :update, :destroy, :recalculate ]
        # Runs inside the pay period lock, before anything is written.
        before_action :reject_stale_import_review_pay, only: [ :create, :update ]

        # GET /api/v1/admin/pay_periods/:pay_period_id/payroll_items
        def index
          @payroll_items = @pay_period.payroll_items.includes(:payroll_item_field_entries, :employee)
          @payroll_items = @payroll_items.reportable if @pay_period.committed?
          reportable_items = @payroll_items.financially_reportable
          base_withholding = reportable_items.sum(:withholding_tax)
          additional_withholding = reportable_items.sum(:additional_withholding)

          render json: {
            payroll_items: @payroll_items.map { |item| payroll_item_json(item) },
            summary: {
              total_gross: reportable_items.sum(:gross_pay),
              total_withholding: base_withholding,
              total_additional_withholding: additional_withholding,
              total_income_tax_withheld: base_withholding + additional_withholding,
              total_social_security: reportable_items.sum(:social_security_tax),
              total_medicare: reportable_items.sum(:medicare_tax),
              total_deductions: reportable_items.sum(:total_deductions),
              total_net: reportable_items.sum(:net_pay),
              # Employer obligations (what Cornerstone deposits with Guam DRT)
              total_employer_social_security: reportable_items.sum(:employer_social_security_tax),
              total_employer_medicare: reportable_items.sum(:employer_medicare_tax),
              total_employer_taxes: reportable_items.sum(:employer_social_security_tax) + reportable_items.sum(:employer_medicare_tax),
              employee_count: reportable_items.count
            }
          }
        end

        # GET /api/v1/admin/pay_periods/:pay_period_id/payroll_items/:id
        def show
          render json: { payroll_item: payroll_item_json(@payroll_item, detailed: true) }
        end

        def update_payment_method
          payment_service = PayrollPaymentMethodService.new(
            payroll_item: @payroll_item,
            method: params[:payment_delivery_method],
            actor: current_user,
            reason: params[:reason],
            confirm_not_paid: params[:confirm_not_paid],
            update_employee_default: params[:update_employee_default],
            retire_existing_check: params[:retire_existing_check],
            confirm_check_cancelled: params[:confirm_check_cancelled],
            cancellation_evidence_reference: params[:cancellation_evidence_reference],
            ip_address: request.remote_ip,
            **(params.key?(:expected_check_number) ? { expected_check_number: params[:expected_check_number] } : {})
          )
          updated = payment_service.call
          render json: {
            payroll_item: payroll_item_json(updated, detailed: true),
            pay_period_status: updated.pay_period.status,
            payment_method_review: { reapproval_pay_period_ids: payment_service.reapproval_pay_period_ids }
          }
        rescue PayrollPaymentMethodService::Error, ActiveRecord::RecordInvalid, PayrollReview::RevisionService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:pay_period_id/payroll_items
        # Add an employee to this pay period
        def create
          unless @pay_period.can_edit?
            return render json: { error: "Cannot modify a committed pay period" }, status: :unprocessable_entity
          end

          employee = Employee.find_by(id: params[:employee_id], company_id: current_company_id)
          unless employee
            return render json: { error: "Employee not found" }, status: :not_found
          end

          if (readiness_blocker = PayrollReadinessPolicy.readiness_blocker_for(pay_period: @pay_period, employee: employee))
            return render json: {
              error: readiness_blocker.reason,
              errors: [ readiness_blocker.reason ],
              code: "employee_readiness_incomplete",
              missing_keys: readiness_blocker.missing_keys
            }, status: :unprocessable_entity
          end
          attrs = payroll_item_params
          if (message = check_fields_refusal!(attrs))
            return render json: { error: message, details: { check_number: [ message ] } }, status: :unprocessable_entity
          end
          fit_reason = fit_override_reason!(attrs)
          wage_rate_hours = attrs.delete(:wage_rate_hours)
          build_attrs = wage_rate_hours.present? ? attrs.except(*PayrollHoursLimit::FIELDS.map(&:to_sym)) : attrs
          @payroll_item = @pay_period.payroll_items.build(build_attrs.merge(employee: employee,
            employment_type: employee.payroll_compensation_on(@pay_period.end_date).employment_type))
          wage_rate_hours = normalize_wage_rate_hours(@payroll_item, wage_rate_hours)
          refuse_hours_text!(attrs, wage_rate_hours)
          refuse_amount_text!(employee)
          refuse_too_many_hours!(attrs, wage_rate_hours, saved_hours: nil, saved_allocations: [])
          require_high_hours_confirmation!(employee, attrs, wage_rate_hours, saved_hours: nil, saved_allocations: [])
          preserve_worksheet_draft!(employee.id, worksheet_touched_fields)

          @payroll_item.payment_delivery_method = employee.payment_delivery_method.presence || "paper_check"
          PayrollBonusInput.manual!(@payroll_item, attrs[:bonus]) if attrs.key?(:bonus)
          sync_pay_rate_from_employee(@payroll_item, employee)
          @payroll_item.mark_payroll_adjustments_overridden! if attrs.key?(:payroll_adjustments)
          @payroll_item.sync_default_payroll_adjustments!(employee)
          apply_wage_rate_hours(@payroll_item, wage_rate_hours, employee) if wage_rate_hours.present?
          if HoursSources::Write.source_for(@payroll_item)
            hours_source_write.accept?(@payroll_item, source: "manual")
          end

          if save_payroll_item_and_clear_exclusion(@payroll_item, employee)
            audit_fit_override!(fit_reason, nil) if fit_reason
            calculate_with_timekeeping!(@payroll_item) if params[:auto_calculate]
            invalidate_prior_calculation!("Payroll employee rows changed after calculation.")
            render json: { payroll_item: payroll_item_json(@payroll_item) }, status: :created
          else
            render json: { errors: @payroll_item.errors.full_messages }, status: :unprocessable_entity
          end
        rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotDestroyed, ActiveRecord::RecordNotUnique, ActiveRecord::RecordNotFound, ArgumentError,
          ::CertifiedPayroll::RateResolver::Error, ::CertifiedPayroll::CalculationError => e
          render json: { errors: [ e.message ] }, status: :unprocessable_entity
        end

        # PATCH/PUT /api/v1/admin/pay_periods/:pay_period_id/payroll_items/:id
        def update
          unless @pay_period.can_edit?
            return render json: { error: "Cannot modify a committed pay period" }, status: :unprocessable_entity
          end
          @payroll_item.reload
          @payroll_item_audit_before_values = AuditRecordSnapshot.values_for(@payroll_item)
          @payroll_item_structured_before = structured_audit_values(PayrollItem.find(@payroll_item.id))

          attrs = payroll_item_params
          if (message = check_fields_refusal!(attrs, current_number: @payroll_item.check_number, payroll_item_id: @payroll_item.id))
            return render json: { error: message, details: { check_number: [ message ] } }, status: :unprocessable_entity
          end
          previous_fit = @payroll_item.withholding_tax_override
          fit_reason = fit_override_reason!(attrs, previous_fit)
          PayrollCorrectionPayBasisGuard.validate!(@payroll_item, proposed_attributes: attrs)
          saved_hours = @payroll_item.attributes.slice("hours_worked", "overtime_hours", "holiday_hours", "pto_hours")
          saved_allocations = @payroll_item.wage_rate_hours
          wage_rate_hours = attrs.delete(:wage_rate_hours)
          attrs[:employment_type] = @payroll_item.employee.payroll_compensation_on(@pay_period.end_date).employment_type
          attrs.delete(:pay_rate)
          wage_rate_hours = normalize_wage_rate_hours(@payroll_item, wage_rate_hours)
          # Text and hours no paycheck could hold are refused before anyone is
          # asked which hours to use; text on a correction paycheck too, as Recalculate does.
          refuse_hours_text!(attrs, wage_rate_hours)
          refuse_amount_text!(@payroll_item.employee)
          refuse_too_many_hours!(attrs, wage_rate_hours, saved_hours: saved_hours, saved_allocations: saved_allocations) unless @payroll_item.correction_entry?
          requested_leave = attrs.slice(:holiday_hours, :pto_hours).stringify_keys
          attrs.except!(*PayrollHoursLimit::FIELDS.map(&:to_sym)) if wage_rate_hours.present?
          entered_hours, = paycheck_hours_for_limit(attrs, wage_rate_hours, saved_hours, saved_allocations)
          regular, overtime = entered_hours.values_at("hours_worked", "overtime_hours")
          manual_change = HoursSources::Write.manual_change?(@payroll_item, regular: regular,
            overtime: overtime, allocations: wage_rate_hours)
          kept_saved_hours = false
          if manual_change
            incoming = HoursSources::Write.incoming_hours(@payroll_item, regular: regular, overtime: overtime)
            unless hours_source_write.accept?(@payroll_item, source: "manual", incoming: incoming)
              kept_saved_hours = true
              attrs.except!(:hours_worked, :overtime_hours)
              wage_rate_hours = nil
              # The saved hours stay beside any new holiday or PTO hours: check what will be saved.
              refuse_too_many_hours!(attrs, nil, saved_hours: saved_hours, saved_allocations: saved_allocations) unless @payroll_item.correction_entry?
            end
          end
          require_high_hours_confirmation!(@payroll_item.employee, attrs, wage_rate_hours,
            saved_hours: saved_hours, saved_allocations: saved_allocations) unless @payroll_item.correction_entry?
          touched_fields = worksheet_touched_fields
          changed_leave = %w[holiday_hours pto_hours].select do |field|
            attrs.key?(field.to_sym) && attrs[field.to_sym].to_d != saved_hours[field].to_d
          end
          holiday_or_pto_changed = changed_leave.any?
          # A Payroll time paycheck priced by rate bucket pays the buckets' own leave hours.
          if (leave_problem = PayrollWageRateInput.scalar_leave_edit_problem(@payroll_item, changed_leave,
              allocations: wage_rate_hours, requested: requested_leave))
            raise ArgumentError, leave_problem
          end
          if kept_saved_hours && !holiday_or_pto_changed
            touched_fields -= PayPeriodWorksheetDrafts::HOURS_FIELDS
          end
          preserve_worksheet_draft!(@payroll_item.employee_id, touched_fields)
          if wage_rate_hours.present?
            apply_wage_rate_hours(@payroll_item, wage_rate_hours, @payroll_item.employee)
          else
            sync_pay_rate_from_employee(@payroll_item, @payroll_item.employee)
          end
          @payroll_item.assign_attributes(attrs.slice(*PayrollHoursLimit::FIELDS.map(&:to_sym)))
          changed_hours = saved_hours.keys.select { |field| @payroll_item.public_send(field).to_d != saved_hours[field].to_d }
          # Track regular and overtime ownership independently so editing only one
          # component (e.g. staff adjusting overtime) preserves client evidence for
          # the untouched component instead of stranding client hours on a later
          # replacement revision.
          existing_evidence = @payroll_item.custom_columns_data.to_h["client_change_evidence"].to_h
          has_client_extra_hours = existing_evidence["kind"] == "extra_hours"
          client_owns_regular = has_client_extra_hours &&
            (existing_evidence.key?("delta_regular_hours") ? existing_evidence["delta_regular_hours"].to_d.positive? : true)
          client_owns_overtime = has_client_extra_hours &&
            existing_evidence["delta_overtime_hours"].to_d.positive?
          bucket_hours_for = lambda do |entries, field|
            entries.to_a.map(&:to_h).group_by { |entry| entry.values_at("employee_wage_rate_id", "source_bucket_key").map(&:to_s) + [ entry["rate"].to_d ] }
              .transform_values { |list| list.sum { |entry| entry[field].to_d } }
              .reject { |_bucket, total| total.zero? }
          end
          regular_changed = changed_hours.include?("hours_worked") ||
            bucket_hours_for.call(saved_allocations, "regular_hours") != bucket_hours_for.call(@payroll_item.wage_rate_hours, "regular_hours")
          overtime_changed = changed_hours.include?("overtime_hours") ||
            bucket_hours_for.call(saved_allocations, "overtime_hours") != bucket_hours_for.call(@payroll_item.wage_rate_hours, "overtime_hours")
          remaining_client_regular = client_owns_regular && !regular_changed
          remaining_client_overtime = client_owns_overtime && !overtime_changed
          clear_client_hours_evidence = if has_client_extra_hours
            !remaining_client_regular && !remaining_client_overtime &&
              ((client_owns_regular && regular_changed) || (client_owns_overtime && overtime_changed))
          else
            regular_changed
          end
          # When every client-owned component changed (or on ordinary regular-hours
          # edits with no client changes), write explicit nil matching main's JSON shape.
          @payroll_item.custom_columns_data = @payroll_item.custom_columns_data.to_h.merge("client_change_evidence" => nil) if clear_client_hours_evidence
          # Staff typed over hours the client added, so what they replaced was the
          # import's hours and the client's together.
          replaced = { "hours_worked" => client_owns_regular, "overtime_hours" => client_owns_overtime }.select { |field, client_owns| client_owns && changed_hours.include?(field) }
          @payroll_item.record_replaced_import_hours(saved_hours.slice(*replaced.keys)) if replaced.any?
          allocations_changed = saved_allocations != @payroll_item.wage_rate_hours
          # Non-client hours (and any component staff took over) can also arrive only through job allocations.
          refresh_client_hours_evidence = has_client_extra_hours && !clear_client_hours_evidence && (changed_hours.any? || allocations_changed)
          @payroll_item.mark_payroll_adjustments_overridden! if attrs.key?(:payroll_adjustments)
          # Pay saved from the import review is entered by hand even when it equals
          # the amount an earlier workbook import wrote.
          if attrs.key?(:salary_override) &&
              (params.key?(:expected_import_id) || @payroll_item.salary_override.to_d != attrs[:salary_override].to_d)
            @payroll_item.clear_imported_period_pay_evidence!
          end

          PayrollBonusInput.manual!(@payroll_item, attrs[:bonus]) if attrs.key?(:bonus)

          if params[:auto_calculate]
            @payroll_item.assign_attributes(attrs.slice(:employee_id, :hours_worked, :overtime_hours, :holiday_hours, :pto_hours))
            timekeeping = build_timekeeping(@payroll_item, prefer_saved_hours: manual_change)
            timekeeping&.prepare!
          end
          if @payroll_item.update(attrs)
            audit_fit_override!(fit_reason, previous_fit) if fit_reason
            if refresh_client_hours_evidence
              sync_client_hours_evidence!(
                @payroll_item,
                keep_regular: remaining_client_regular,
                keep_overtime: remaining_client_overtime,
                allocations_changed: allocations_changed
              )
            end
            calculate_with_timekeeping!(@payroll_item, prepared_timekeeping: timekeeping) if params[:auto_calculate]
            invalidate_prior_calculation!("Payroll employee rows changed after calculation.")
            render json: { payroll_item: payroll_item_json(@payroll_item) }
          else
            render json: { errors: @payroll_item.errors.full_messages }, status: :unprocessable_entity
          end
        rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound, ActiveRecord::RecordNotUnique, ArgumentError,
          ::CertifiedPayroll::RateResolver::Error, ::CertifiedPayroll::CalculationError => e
          render json: { errors: [ e.message ] }, status: :unprocessable_entity
        end

        # DELETE /api/v1/admin/pay_periods/:pay_period_id/payroll_items/:id
        def destroy
          unless @pay_period.can_edit?
            return render json: { error: "Cannot modify a committed pay period" }, status: :unprocessable_entity
          end
          @payroll_item.reload

          if (resolution = @payroll_item.status_removal_resolution)
            return render json: { errors: [ resolution ] }, status: :unprocessable_entity
          end
          # Removing the row ends every saved draft edit for that employee.
          preserve_worksheet_draft!(@payroll_item.employee_id, PayPeriodWorksheetDrafts::ALL_FIELDS)

          ActiveRecord::Base.transaction(requires_new: true) do
            PayPeriodExcludedEmployee.create_or_find_by!(
              pay_period: @pay_period,
              employee: @payroll_item.employee
            ) do |exclusion|
              exclusion.excluded_by = current_user
              exclusion.reason = "Removed from pay period"
            end
            # Invalidate an approval before the paycheck (and its frozen loan
            # schedule lines) is removed.
            invalidate_prior_calculation!("A payroll employee row was removed after calculation.")
            @payroll_item.destroy!
          end

          head :no_content
        rescue ActiveRecord::DeleteRestrictionError, ActiveRecord::RecordInvalid, ActiveRecord::RecordNotDestroyed => e
          render json: { errors: [ @payroll_item.status_removal_resolution || e.message ] }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:pay_period_id/payroll_items/:id/reset_certified_pay
        # The only way to clear certified pay from a paycheck
        # (docs/certified-payroll/CALCULATION_DESIGN.md §1.4 step 3): zeros its
        # hours and pay, removes its certified lines and invalidates the run.
        # Works with the certified switch on or off; ResetPay writes the audit row.
        def reset_certified_pay
          item = ::CertifiedPayroll::ResetPay.call!(payroll_item: @payroll_item, actor: current_user, reason: params[:reason])
          render json: { payroll_item: payroll_item_json(item) }
        rescue ::CertifiedPayroll::ResetPay::Invalid => e
          render json: { errors: [ e.message ] }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/pay_periods/:pay_period_id/payroll_items/:id/recalculate
        def recalculate
          unless @pay_period.can_edit?
            return render json: { error: "Cannot modify a committed pay period" }, status: :unprocessable_entity
          end
          @payroll_item.reload
          preserve_worksheet_draft!(@payroll_item.employee_id, [])
          PayrollCorrectionPayBasisGuard.validate!(@payroll_item)

          sync_pay_rate_from_employee(@payroll_item, @payroll_item.employee)
          @payroll_item.employment_type = @payroll_item.employee.payroll_compensation_on(@pay_period.end_date).employment_type
          @payroll_item.sync_default_payroll_adjustments!(@payroll_item.employee)
          calculate_with_timekeeping!(@payroll_item)
          invalidate_prior_calculation!("A payroll employee row was recalculated outside the full payroll calculation.")
          render json: { payroll_item: payroll_item_json(@payroll_item) }
        rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound, ActiveRecord::RecordNotUnique, ArgumentError,
          ::CertifiedPayroll::RateResolver::Error, ::CertifiedPayroll::CalculationError => e
          render json: { errors: [ e.message ] }, status: :unprocessable_entity
        end

        private

        def audit_record
          @payroll_item
        end

        # Create lists what was entered; update lists what changed. A removal
        # is described by its headline alone. Job-hour splits and payroll field
        # rows have no flat value, so they are named without one.
        def audit_record_changes
          empty = { before_values: {}, after_values: {}, changed_fields: [], redacted_fields: [] }
          return empty unless @payroll_item&.persisted?

          changes = if @payroll_item_audit_before_values
            AuditRecordSnapshot.changes_from(@payroll_item, @payroll_item_audit_before_values)
          elsif action_name == "create"
            entered = AuditRecordSnapshot.values_for(@payroll_item).reject { |_field, value| value.blank? || (value.is_a?(Numeric) && value.zero?) }
            empty.merge(after_values: entered, changed_fields: entered.keys.sort)
          else
            return empty
          end
          # Both sides are read from the database so stored values compare alike.
          before = @payroll_item_structured_before || {}
          after = structured_audit_values(PayrollItem.find(@payroll_item.id))
          structured = after.keys.select { |field| after[field] != (before[field] || []) }
          changes.merge(changed_fields: (changes[:changed_fields] | structured).sort)
        end

        # Every payroll field entry attribute staff can submit (see
        # payroll_item_params), plus the loan request intent a replace_request
        # can clear, so an edit to any one of them is noticed.
        AUDITED_FIELD_ENTRY_ATTRIBUTES = %w[
          id payroll_field_definition_id label kind tax_treatment category reporting_group
          amount source employee_paid employer_paid active notes
        ].freeze

        # Job-hour splits and payroll field rows have no single value; their
        # contents are compared to tell whether a save changed them.
        def structured_audit_values(item)
          {
            "wage_rate_hours" => Array(item.wage_rate_hours).map { |row| row.to_h.stringify_keys.except("source_lines") },
            "payroll_field_entries" => item.payroll_item_field_entries.map do |entry|
              entry.attributes.slice(*AUDITED_FIELD_ENTRY_ATTRIBUTES)
                .merge(entry.metadata.to_h.slice(*PayrollFieldRequestIntent::METADATA_KEYS))
                .transform_values(&:to_s)
            end.sort_by(&:to_s)
          }
        end

        def audit_record_metadata(_record)
          return {} unless @payroll_item

          employee = @payroll_item.employee
          {
            employee_id: @payroll_item.employee_id,
            employee_name: employee&.full_name,
            owner_pay: PayrollStandingChange.where(company_id: current_company_id, employee_id: @payroll_item.employee_id,
              kind: "owner_pay", active: true).exists?,
            auto_calculated: ActiveModel::Type::Boolean.new.cast(params[:auto_calculate]) || nil,
            source: ("import_review" if params.key?(:expected_import_id))
          }.compact
        end

        # The import review saves a person's missing period pay through create
        # or update. Refuse it when that review is no longer the current one,
        # or when someone has already entered pay for that person.
        def reject_stale_import_review_pay
          return unless params.key?(:expected_import_id)

          current = PayrollImport::CurrentReview.import_record_for(@pay_period)
          item = @payroll_item&.reload || @pay_period.payroll_items.find_by(employee_id: params[:employee_id])
          pay_already_entered = PayrollImport::LivePreviewRowState.manual_period_pay(item).present?
          return if current && current.id == params[:expected_import_id].to_i && !pay_already_entered &&
            portal_selections_current?(current)

          render json: {
            error: "This review is out of date or someone already entered this pay. Nothing was saved. Reload the review to see the current amounts.",
            code: "stale_import_review"
          }, status: :conflict
        end

        # A newer portal revision replaces the review even though the retained
        # import record is unchanged; apply refuses it, so the pay save must too.
        def portal_selections_current?(import_record)
          revision_id = import_record.payroll_intake_session.evidence_snapshot["payroll_submission_id"]
          if revision_id
            source = PayrollSubmission.find_by(id: revision_id, company_id: @pay_period.company_id)
            return false unless source && source.period.pay_period_id == @pay_period.id

            source.period.lock!
            return false unless source.period.current_submission.id == source.id
          end
          import_record.submission_imports.all? do |selection|
            selection.period.lock!
            selection.validate_current!
            true
          rescue ArgumentError
            false
          end
        end

        def fit_override_reason!(attrs, previous = nil)
          return unless attrs.key?(:withholding_tax_override)
          return if PayrollItem.type_for_attribute("withholding_tax_override").cast(attrs[:withholding_tax_override]) == previous

          unless @pay_period.status.in?(%w[draft calculated])
            raise ArgumentError, "Unapprove payroll before changing the Guam income tax override"
          end

          AdminOverrideService.reason!(params[:fit_override_reason])
        end

        def audit_fit_override!(reason, previous)
          previous_domain_audit = Current.domain_audit_recorded
          AuditLog.record!(user: current_user, company_id: @pay_period.company_id, action: "payroll_item#fit_override",
            record_type: "PayrollItem", record_id: @payroll_item.id, subject_name: @payroll_item.employee.full_name,
            metadata: { pay_period_id: @pay_period.id, employee_id: @payroll_item.employee_id,
              employee_name: @payroll_item.employee.full_name, reason: reason, changed_fields: [ "withholding_tax_override" ],
              before_values: { withholding_tax_override: previous },
              after_values: { withholding_tax_override: @payroll_item.withholding_tax_override } })
        ensure
          Current.domain_audit_recorded = previous_domain_audit
        end

        # Draft fields each single-item edit writes, for the B-06 overlap check.
        WORKSHEET_DRAFT_FIELD_INPUTS = {
          "hours" => %w[hours_worked overtime_hours holiday_hours pto_hours wage_rate_hours],
          "salary_override" => %w[salary_override],
          "bonus" => %w[bonus],
          "tips" => %w[reported_tips],
          "tips_paid_out" => %w[tips_paid_out],
          "payroll_field_inputs" => %w[payroll_field_entries]
        }.freeze

        def worksheet_touched_fields
          submitted = params.fetch(:payroll_item, {}).keys.map(&:to_s)
          WORKSHEET_DRAFT_FIELD_INPUTS.select { |_field, inputs| submitted.intersect?(inputs) }.keys
        end

        # Any later 4xx rolls this back with the edit (see the lock below).
        def preserve_worksheet_draft!(employee_id, fields)
          touched = fields == PayPeriodWorksheetDrafts::ALL_FIELDS || fields.any? ? { employee_id => fields } : {}
          @worksheet_drafts.preserve_through_change!(touched: touched, expectation: PayPeriodWorksheetDrafts.expectation(params))
        end

        def with_financial_pay_period_lock
          PayPeriodWorksheetDrafts.with_lock(@pay_period, actor: current_user, requires_new: true) do |drafts|
            @worksheet_drafts = drafts
            yield
            # Actions render calculation errors locally. Roll back the input
            # save too, so failed recalculation cannot leave old totals behind.
            raise ActiveRecord::Rollback if response.status >= 400
          end
          if @history_calculation_failed
            # Input changes roll back above, but the prior calculation must no
            # longer be approvable after a strict history hold was discovered.
            @pay_period.reload.with_financial_lock do
              invalidate_prior_calculation!("Benefit or retirement history needs administrator or accountant review before calculation.")
            end
          end
        end

        def build_timekeeping(payroll_item, prefer_saved_hours: false)
          return if payroll_item.timekeeping_source == "correction_reference"

          PayrollTimeAllocationService.new(payroll_item: payroll_item, hours_write: hours_source_write, prefer_saved_hours: prefer_saved_hours)
        end

        def calculate_with_timekeeping!(payroll_item, prepared_timekeeping: nil)
          PayrollFrozenLines.release!(@pay_period, reason: "A payroll employee row was recalculated after approval.")
          PayrollItem.transaction(requires_new: true) do
            PayrollWageRateInput.prepare_for_recalculation!(payroll_item, @pay_period)
            if prepared_timekeeping
              prepared_timekeeping.apply!
            else
              build_timekeeping(payroll_item)&.call!
            end
            payroll_item.calculate!
          end
        rescue PayrollCalculationHistory::HoldError
          @history_calculation_failed = true
          raise
        end

        def invalidate_prior_calculation!(reason)
          @pay_period.invalidate_calculation!(reason: reason)
        end

        def set_pay_period
          @pay_period = PayPeriod.find_by(id: params[:pay_period_id], company_id: current_company_id)
          return if @pay_period

          render json: { error: "Pay period not found", details: {} }, status: :not_found
        end

        def set_payroll_item
          @payroll_item = @pay_period.payroll_items.includes(:payroll_item_field_entries).find_by(id: params[:id])
          return if @payroll_item

          render json: { error: "Payroll item not found", details: {} }, status: :not_found
        end

        # Non-client hours (and any component staff took over via a targeted edit)
        # are carried into both the applied and baseline snapshots so a corrected
        # revision removes or replaces only the client's untouched contribution
        # without losing staff edits.
        def sync_client_hours_evidence!(item, keep_regular: nil, keep_overtime: nil, allocations_changed: true)
          evidence = item.custom_columns_data.to_h["client_change_evidence"]
          return unless evidence.is_a?(Hash) && evidence["kind"] == "extra_hours" && evidence["applied_hours"].is_a?(Hash)

          keep_regular = evidence.key?("delta_regular_hours") ? evidence["delta_regular_hours"].to_d.positive? : true if keep_regular.nil?
          keep_overtime = evidence["delta_overtime_hours"].to_d.positive? if keep_overtime.nil?
          other = %w[holiday_hours]
          other.unshift("overtime_hours") unless keep_overtime
          other.unshift("regular_hours") unless keep_regular

          # Paid time off is no part of these hours, whoever owns it, and neither
          # is a job that is only there for the client's paid time off.
          own = PayrollIntake::ClientPaidLeave.without(item)
          current = PayrollIntake::ClientChangeApplier.evidence_allocations(own.wage_rate_hours)
          # Rows without a saved job or bucket are told apart by their rate.
          bucket = lambda do |entry|
            legacy = entry["employee_wage_rate_id"].blank? && entry["source_bucket_key"].blank?
            [ entry["employee_wage_rate_id"], entry["source_bucket_key"], (entry["rate"].to_d if legacy) ]
          end
          by_bucket = current.index_by(&bucket)
          baseline = Array(evidence["baseline_allocations"]).map(&:to_h)
          was_empty_baseline = baseline.empty?
          # Staff own every non-client hour, so a bucket dropped from the
          # allocations keeps none of its earlier staff-owned hours.
          cleared = other.index_with { 0.0 }
          baseline = baseline.map { |entry| entry.merge(cleared, by_bucket.fetch(bucket.call(entry), {}).slice(*other)) }
          if !was_empty_baseline || allocations_changed
            current.each do |entry|
              next if baseline.any? { |row| bucket.call(row) == bucket.call(entry) }
              next if other.all? { |field| entry[field].to_d.zero? }

              zeroed = {}
              if keep_regular
                client_reg = client_delta_for_bucket(evidence, entry, "delta_regular_hours")
                zeroed["regular_hours"] = was_empty_baseline ? [ entry["regular_hours"].to_d - client_reg, 0.to_d ].max.to_f : 0.0
              end
              if keep_overtime
                client_ot = client_delta_for_bucket(evidence, entry, "delta_overtime_hours")
                zeroed["overtime_hours"] = was_empty_baseline ? [ entry["overtime_hours"].to_d - client_ot, 0.to_d ].max.to_f : 0.0
              end
              baseline << entry.merge(zeroed)
            end
          end

          applied_hours_fields = other & PayrollIntake::ClientChangeApplier::EVIDENCE_HOURS
          applied_hours = evidence["applied_hours"].except("pto_hours").merge(applied_hours_fields.to_h { |field| [ field, own.public_send(field).to_d.to_s("F") ] })
          applied_hours["hours_worked"] = item.hours_worked.to_d.to_s("F") unless keep_regular
          updated_evidence = evidence.merge("applied_hours" => applied_hours, "applied_allocations" => current, "baseline_allocations" => baseline)
          unless keep_overtime
            updated_evidence["delta_overtime_hours"] = "0.0" if evidence.key?("delta_overtime_hours")
            updated_evidence["overtime_hours"] = "0" if evidence.key?("overtime_hours")
            updated_evidence["baseline_overtime_hours"] = item.overtime_hours.to_d.to_s("F") if evidence.key?("baseline_overtime_hours")
            updated_evidence["applied_overtime_hours"] = item.overtime_hours.to_d.to_s("F") if evidence.key?("applied_overtime_hours")
          end
          unless keep_regular
            updated_evidence["delta_regular_hours"] = "0.0" if evidence.key?("delta_regular_hours")
            updated_evidence["regular_hours"] = "0" if evidence.key?("regular_hours")
            updated_evidence["baseline_regular_hours"] = item.hours_worked.to_d.to_s("F") if evidence.key?("baseline_regular_hours")
            updated_evidence["applied_regular_hours"] = item.hours_worked.to_d.to_s("F") if evidence.key?("applied_regular_hours")
          end
          if evidence.key?("delta_regular_hours") || evidence.key?("delta_overtime_hours")
            remaining_total = updated_evidence["delta_regular_hours"].to_d + updated_evidence["delta_overtime_hours"].to_d
            updated_evidence["reviewed_value"] = PayrollIntake::ExtraHoursPolicy.format_hours(remaining_total) if remaining_total.positive?
          end
          item.update_columns(custom_columns_data: item.custom_columns_data.to_h.merge("client_change_evidence" => updated_evidence))
        end

        def client_delta_for_bucket(evidence, entry, delta_key)
          entries = Array(evidence["entries"])
          if entries.any?
            entries.sum do |sub|
              sub["employee_wage_rate_id"].to_s == entry["employee_wage_rate_id"].to_s ? sub[delta_key].to_d : 0.to_d
            end
          elsif evidence["employee_wage_rate_id"].blank? || evidence["employee_wage_rate_id"].to_s == entry["employee_wage_rate_id"].to_s
            evidence[delta_key].to_d
          else
            0.to_d
          end
        end

        # A paycheck's check number, date and memo are written under the check
        # write lock (its prefix is already held here by the run's
        # organization, company and pay period locks). A typed number is
        # stored stripped and follows the rules of every other assignment, by
        # number identity: never a voided or replaced check's number, never
        # one another check carries (padded or not). Returns why the number
        # is refused, or nil.
        def check_fields_refusal!(attrs, current_number: nil, payroll_item_id: nil)
          return unless (attrs.keys.map(&:to_s) & %w[check_number check_date check_memo]).any?

          CheckWriteLock.lock!(company_id: @pay_period.company_id, pay_period_ids: [ @pay_period.id ])
          return unless attrs.key?(:check_number)

          number = attrs[:check_number] = attrs[:check_number].to_s.strip.presence
          return if number.nil? || CheckNumberIdentity.same?(number, current_number)

          conflict = @pay_period.company.check_number_conflicts([ number ], excluding_payroll_item_ids: Array(payroll_item_id))[number]
          return unless conflict

          conflict == :retired ? Company.retired_check_number_message(number) : "Check number #{number} is already used by another check"
        end

        # More hours than the pay period could hold (PayrollHoursLimit, the same
        # rule the Edit paycheck window uses): refused before anything is saved.
        def refuse_too_many_hours!(attrs, wage_rate_hours, saved_hours:, saved_allocations:)
          entered, already = paycheck_hours_for_limit(attrs, wage_rate_hours, saved_hours, saved_allocations)
          message = PayrollHoursLimit.message(entered, already, @pay_period.start_date, @pay_period.end_date)
          raise ArgumentError, message if message
        end

        def require_high_hours_confirmation!(employee, attrs, wage_rate_hours, saved_hours:, saved_allocations:)
          entered, already = paycheck_hours_for_limit(attrs, wage_rate_hours, saved_hours, saved_allocations)
          PayrollHoursLimit.require_confirmation!(entered, already, period: @pay_period, employee: employee,
            confirmation: high_hours_confirmation(employee.id), wage_rates: wage_rate_hours,
            also: PayrollIntake::TimeOffJobs.question(@payroll_item, entries: wage_rate_hours,
              worked: PayrollHoursLimit.total(entered, PayrollHoursLimit::WORKED_FIELDS), pto: entered["pto_hours"]))
        end

        def paycheck_hours_for_limit(attrs, wage_rate_hours, saved_hours, saved_allocations)
          if wage_rate_hours.present?
            entered = PayrollHoursLimit.across_entries(wage_rate_hours)
            if @payroll_item&.certified_calculated_at.present?
              # Certified lines already set worked hours. The buckets only add leave.
              return [ entered.merge(saved_hours.slice("hours_worked", "overtime_hours")), saved_hours ]
            end
            already = saved_allocations.any? ? PayrollHoursLimit.across_entries(saved_allocations) : saved_hours
            [ entered, already ]
          else
            [ saved_hours.to_h.merge(attrs.slice(*PayrollHoursLimit::FIELDS.map(&:to_sym)).stringify_keys), saved_hours ]
          end
        end

        # "400 hours" would be 0 to the limit and 400 to the calculator: refuse it.
        def refuse_hours_text!(attrs, wage_rate_hours)
          typed = { "regular" => attrs[:hours_worked], "overtime" => attrs[:overtime_hours], "holiday" => attrs[:holiday_hours],
                    "pto" => attrs[:pto_hours], "wage_rates" => wage_rate_hours }
          text_problem = PayrollHoursLimit.not_a_number_message(typed)
          raise ArgumentError, text_problem if text_problem
        end

        # "500abc" would pay 500.00 as a custom earning, and a deduction or
        # add or subtract line would be dropped without a word: refuse it.
        def refuse_amount_text!(employee)
          message = PayrollAmountText.first_message(params[:payroll_item], [ *PayrollAmountText::PAYCHECK_LISTS, "payroll_field_entries" ], person: employee&.full_name)
          raise ArgumentError, message if message
        end

        def payroll_item_params
          permitted = params.require(:payroll_item).permit(
            :employee_id, :employment_type, :pay_rate,
            :hours_worked, :overtime_hours, :holiday_hours, :pto_hours,
            :bonus, :additional_withholding, :additional_withholding_override, :withholding_tax_adjustment, :withholding_tax_override, :check_number,
            :salary_override, :non_taxable_pay, :reported_tips, :tips_paid_out, :service_charge_wages,
            :qualified_overtime_compensation,
            :check_date, :check_memo,
            wage_rate_hours: [
              :source_bucket_key,
              :employee_wage_rate_id, :label, :rate, :regular_hours,
              :overtime_hours, :holiday_hours, :pto_hours, :is_primary, :active,
              { source_lines: [ :source_time_entry_id, :line_key, :source_time_entry_version, :source_kind, :original_work_date, :total_hours, :regular_hours, :overtime_hours ] }
            ],
            custom_earnings: [ :label, :amount ],
            custom_deductions: [ :label, :amount ],
            payroll_adjustments: [ :label, :amount, :treatment, :notes, :active ],
            payroll_field_entries: [
              :id, :payroll_field_definition_id, :label, :kind, :tax_treatment,
              :category, :reporting_group, :amount, :source, :employee_paid, :employer_paid,
              :active, :notes, :replace_request
            ]
          )

          attrs = permitted.except(:wage_rate_hours, :custom_earnings, :custom_deductions, :payroll_adjustments, :payroll_field_entries).to_h.symbolize_keys
          attrs[:wage_rate_hours] = permitted[:wage_rate_hours] if permitted[:wage_rate_hours].present?
          attrs[:custom_earnings] = permitted[:custom_earnings]&.map(&:to_h) || [] if params.dig(:payroll_item, :custom_earnings)
          attrs[:custom_deductions] = PayrollItem.normalize_custom_deduction_entries(permitted[:custom_deductions]) if params.dig(:payroll_item, :custom_deductions)
          attrs[:payroll_adjustments] = PayrollItem.normalize_payroll_adjustments(permitted[:payroll_adjustments]) if params.dig(:payroll_item, :payroll_adjustments)
          if params.dig(:payroll_item, :payroll_field_entries).present?
            normalized_entries = normalize_payroll_field_entries(permitted[:payroll_field_entries])
            attrs[:payroll_item_field_entries_attributes] = normalized_entries if normalized_entries.present?
          end
          attrs
        end

        def normalize_payroll_field_entries(entries)
          rows = Array(entries).map { |entry| entry.respond_to?(:to_unsafe_h) ? entry.to_unsafe_h : entry.to_h }
          # Reject invalid request flags before the legacy malformed-row rescue;
          # an invalid explicit instruction must not silently disappear.
          rows.each { |data| PayrollFieldRequestIntent.replace_request?(data) }
          rows.filter_map do |data|
            amount = BigDecimal(data["amount"].to_s)
            label = data["label"].to_s.strip
            next if label.blank? || amount.negative? || !amount.finite?

            field = nil
            if data["payroll_field_definition_id"].present?
              field = PayrollFieldDefinition.find_by(id: data["payroll_field_definition_id"], company_id: current_company_id)
              raise ActiveRecord::RecordNotFound, "Payroll field definition no longer exists for this company" unless field
            end

            existing_entry = nil
            if data["id"].present?
              raise ActiveRecord::RecordNotFound, "Payroll field entry IDs cannot be submitted when creating a payroll item" unless @payroll_item

              existing_entry = @payroll_item.payroll_item_field_entries.find_by(id: data["id"])
              raise ActiveRecord::RecordNotFound, "Payroll field entry no longer exists for this payroll item" unless existing_entry
              raise ActiveRecord::RecordNotFound, "Payroll field entry is inactive and cannot be edited" unless existing_entry.active?
            end

            source = normalized_payroll_field_entry_source(data["source"])
            payload = {
              id: data["id"],
              payroll_field_definition_id: field&.id,
              label: label,
              kind: data["kind"].presence || field&.kind,
              tax_treatment: data["tax_treatment"].presence || field&.tax_treatment,
              category: data["category"].presence || field&.category || "other",
              reporting_group: PayrollReportingGroups.normalize(data["reporting_group"].presence || field&.reporting_group),
              amount: amount.round(2),
              source: source,
              employee_paid: ActiveModel::Type::Boolean.new.cast(data.key?("employee_paid") ? data["employee_paid"] : field&.employee_paid?),
              employer_paid: ActiveModel::Type::Boolean.new.cast(data.key?("employer_paid") ? data["employer_paid"] : field&.employer_paid?),
              active: data.key?("active") ? ActiveModel::Type::Boolean.new.cast(data["active"]) : true,
              notes: data["notes"].to_s.strip.presence
            }
            payload = payload.compact.merge(notes: payload[:notes])
            if source == "manual" && existing_entry&.metadata.is_a?(Hash)
              replace_request = PayrollFieldRequestIntent.replace_request?(data)
              preserve_request = !replace_request && PayrollFieldRequestIntent.unchanged_echo?(existing_entry, amount.round(2))
              payload[:metadata] = preserve_request ? existing_entry.metadata : existing_entry.metadata.except("uncapped_amount", "loan_requested_amount")
            end
            payload
          rescue ArgumentError, FloatDomainError
            nil
          end
        end

        def normalized_payroll_field_entry_source(value)
          source = value.to_s
          %w[manual employee_default].include?(source) ? source : "manual"
        end

        def save_payroll_item_and_clear_exclusion(payroll_item, employee)
          return false unless payroll_item.valid?

          ActiveRecord::Base.transaction(requires_new: true) do
            payroll_item.save!
            @pay_period.pay_period_excluded_employees.where(employee_id: employee.id).find_each(&:destroy!)
          end

          true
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

        def payroll_item_json(item, detailed: false)
          json = {
            id: item.id,
            payroll_included: item.payroll_included?,
            # Regular and overtime hours came from certified hours (CALCULATION_DESIGN.md §1.4).
            certified_hours: item.certified_calculated_at.present?,
            employee_id: item.employee_id,
            employee_name: item.employee_full_name,
            contractor_pay_type: item.employee&.contractor_pay_type,
            employment_type: item.employment_type,
            pay_rate: item.pay_rate,
            salary_override: item.salary_override,
            period_pay_evidence: item.custom_columns_data.to_h["period_pay_evidence"],
            non_taxable_pay: item.non_taxable_pay,
            hours_worked: item.hours_worked,
            hours_source_label: HoursSources::Write.label_for(HoursSources::Write.source_for(item)),
            scheduled_hours: item.scheduled_hours,
            overtime_hours: item.overtime_hours,
            holiday_hours: item.holiday_hours,
            pto_hours: item.pto_hours,
            timekeeping_source: item.timekeeping_source,
            correction_pay_basis_hold: PayrollCorrectionPayBasisGuard.hold_reason(item) || TimeTracking::SourceEarningsConservation.hold_reason(item),
            timekeeping_context_snapshot: item.timekeeping_context_snapshot,
            total_hours: item.total_hours,
            bonus: item.bonus,
            bonus_source: item.bonus_source,
            imported_bonus: item.imported_bonus,
            reported_tips: item.reported_tips,
            tips_paid_out: item.tips_paid_out,
            cash_tips_reported: item.cash_tips_reported,
            service_charge_wages: item.service_charge_wages,
            qualified_overtime_compensation: item.qualified_overtime_compensation,
            gross_pay: item.gross_pay,
            withholding_tax: item.withholding_tax,
            social_security_tax: item.social_security_tax,
            medicare_tax: item.medicare_tax,
            additional_medicare_tax: item.additional_medicare_tax,
            fit_taxable_wages: item.fit_taxable_wages,
            social_security_taxable_wages: item.social_security_taxable_wages,
            social_security_taxable_tips: item.social_security_taxable_tips,
            medicare_taxable_wages: item.medicare_taxable_wages,
            additional_medicare_taxable_wages: item.additional_medicare_taxable_wages,
            tax_rule_snapshot: item.tax_rule_snapshot,
            retirement_rule_snapshot: item.retirement_rule_snapshot,
            retirement_payment: item.retirement_payment,
            additional_withholding: item.additional_withholding,
            additional_withholding_override: item.additional_withholding_override,
            withholding_tax_adjustment: item.withholding_tax_adjustment,
            withholding_tax_override: item.withholding_tax_override,
            total_deductions: item.total_deductions,
            net_pay: item.net_pay,
            employer_social_security_tax: item.employer_social_security_tax,
            employer_medicare_tax: item.employer_medicare_tax,
            employer_retirement_match: item.employer_retirement_match,
            employer_roth_retirement_match: item.employer_roth_retirement_match,
            roth_retirement_payment: item.roth_retirement_payment,
            loan_payment: item.loan_payment,
            insurance_payment: item.insurance_payment,
            check_number: item.check_number,
            payment_delivery_method: item.payment_delivery_method,
            effective_payment_delivery_method: item.effective_payment_delivery_method,
            earnings_statement_eligible: EarningsStatementEligibility.printable?(item),
            employee_payment_delivery_method: item.employee.payment_delivery_method,
            payment_method_change: PayrollPaymentMethodEligibility.new(item).call,
            check_printed_at: item.check_printed_at,
            check_prepared_at: item.check_prepared_at,
            check_date: item.check_date,
            check_memo: item.check_memo,
            custom_earnings: item.custom_earnings || [],
            custom_deductions: item.custom_deductions || [],
            payroll_adjustments: item.payroll_adjustments || [],
            payroll_field_entries: item.payroll_item_field_entries.map { |entry| payroll_field_entry_json(entry) },
            # The YTD the paycheck's statement prints, not the calculation snapshot.
            ytd_gross: statement_ytd.call(item).gross,
            ytd_net: statement_ytd.call(item).net,
            wage_rate_hours: item.wage_rate_hours,
            client_paid_time_off: PayrollIntake::TimeOffJobs.for_worksheet(item)
          }

          if detailed
            json[:certified_hours_entered] = CertifiedPayrollTimeEntry.where(pay_period_id: item.pay_period_id, employee_id: item.employee_id).exists?
            json[:pay_rate_explanation] = PayrollCompensationImpact.explanation(item, period: @pay_period)
            json[:check_status] = item.check_status
            confirmation = item.direct_deposit_payment_confirmation
            json[:payment_confirmation] = confirmation && {
              settled_on: confirmation.settled_on.iso8601,
              bank_reference: confirmation.bank_reference,
              confirmed_at: confirmation.created_at.iso8601
            }
            json[:component_disclosure] = PayrollItemDisclosure.new(item).as_json
            date = item.pay_period.pay_date
            note = PayrollBridgeOverlap.staff_note(PayrollBridgeOverlap.for_employee(employee: item.employee, year: date.year, through: date))
            json[:ytd_review] = { required: true, message: note } if note
            # Include full YTD breakdown
            json[:ytd] = {
              gross: statement_ytd.call(item).gross,
              net: statement_ytd.call(item).net,
              withholding_tax: statement_ytd.call(item).withholding_tax,
              additional_withholding: statement_ytd.call(item).additional_withholding,
              social_security_tax: statement_ytd.call(item).social_security_tax,
              medicare_tax: statement_ytd.call(item).medicare_tax,
              retirement: item.ytd_retirement
            }
          end

          json
        end

        def normalize_wage_rate_hours(payroll_item, entries)
          return if entries.blank?

          refuse_hours_text!({}, entries)
          rated = PayrollWageRateInput.normalize(payroll_item: payroll_item, entries: entries)
          raise ArgumentError, "Give each wage-rate row with hours a label." if PayrollHoursLimit.unlabeled_rate_hours?(rated)

          normalized = payroll_item.normalize_wage_rate_hours(rated)
          raise ArgumentError, "Give at least one wage-rate row a label." if normalized.empty?
          normalized
        end

        def apply_wage_rate_hours(payroll_item, wage_rate_hours, employee)
          unless employee.payroll_compensation_on(@pay_period.end_date).hourly_pay_basis? || payroll_item.timekeeping_source == "correction_reference"
            raise ArgumentError, "This employee now uses salary or flat-fee pay. Reload the worksheet and review the current pay setup before calculating; hourly rate entries were not applied."
          end
          payroll_item.wage_rate_hours = wage_rate_hours
          entries = payroll_item.wage_rate_hours
          # A certified paycheck's scalar hours come from certified lines (CALCULATION_DESIGN.md §1.4 step 2).
          unless payroll_item.certified_calculated_at.present?
            payroll_item.hours_worked = entries.sum { |entry| entry["regular_hours"].to_f }
            payroll_item.overtime_hours = entries.sum { |entry| entry["overtime_hours"].to_f }
          end
          payroll_item.holiday_hours = entries.sum { |entry| entry["holiday_hours"].to_f }
          payroll_item.pto_hours = entries.sum { |entry| entry["pto_hours"].to_f }

          primary_entry = entries.find { |entry| entry["is_primary"] } || entries.first
          unless payroll_item.timekeeping_source == "correction_reference" || PayrollWageRateInput.keeps_applied_pay_rate?(payroll_item)
            payroll_item.pay_rate = primary_entry ? primary_entry["rate"].to_f : employee.payroll_rate_on(payroll_item.pay_period.end_date)
          end
        end

        # Open payroll pays the rate in effect on the pay period end date (M3-4).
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

          payroll_item.pay_rate = employee.default_payroll_rate_on(payroll_item.pay_period.end_date)
        end

        def statement_ytd
          @statement_ytd ||= StatementYtdFigures.new
        end
      end
    end
  end
end
