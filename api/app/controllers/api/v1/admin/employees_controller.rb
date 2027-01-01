# frozen_string_literal: true

module Api
  module V1
    module Admin
      class EmployeesController < BaseController
        include Auditable
        include RecurringPayItemSetupMutation
        include EmployeeContactLoginRejectionGuard
        include EmployeeLastPaidList

        # What POST reveal_tax_id may return, and what to call it.
        REVEALABLE_TAX_IDS = { "ssn" => "Social Security number", "contractor_ein" => "EIN" }.freeze

        audit_actions :terminate, :reactivate, :deactivate
        before_action :set_employee, only: [
          :show, :update, :cancel_scheduled_compensation, :destroy, :terminate, :reactivate, :deactivate, :transition_tax_classification,
          :resolve_configuration_review_item, :review_intake_exception, :reveal_tax_id
        ]
        before_action :validate_department_scope!, only: [ :create, :update ]
        before_action :validate_employee_company_context!, only: [ :create, :update ]
        before_action :require_super_admin!, only: :transition_tax_classification
        before_action :require_manager_or_admin!, only: :terminate
        around_action :with_recurring_pay_item_setup_invalidation, only: :update

        # GET /api/v1/admin/employees
        def index
          contact_context = EmployeeContactValidator.contact_details_context(company: current_company)
          employees = Employee.where(company_id: current_company_id)
          if params[:eligible_pay_period_id].present?
            period = PayPeriod.find_by(id: params[:eligible_pay_period_id], company_id: current_company_id)
            return render json: { error: "Pay period not found" }, status: :not_found unless period

            employees = employees.eligible_for_payroll_run(period, explicitly_selected: true)
            # The pay-run worksheet shows the rates that payroll will use.
            @rates_on = period.end_date
          elsif params[:rates_on].present?
            parsed = parse_bounded_period_rates_on(params[:rates_on])
            return render json: { error: "rates_on must be the end date of a pay period for this company (YYYY-MM-DD)" }, status: :unprocessable_entity unless parsed

            @rates_on = parsed
          end
          not_paid = not_paid_recently(employees) if last_paid_requested?
          employees = not_paid && not_paid_recently_filter? ? not_paid : apply_filters(employees)
          needs_contact_details_count = employees.needs_contact_details(flagged_emails: contact_context[:flagged_emails]).count
          if needs_contact_details_filter_active?
            employees = employees.needs_contact_details(flagged_emails: contact_context[:flagged_emails])
          end
          employees = apply_sort(employees)
          employees = employees.includes(:department, :employee_wage_rates, :employee_work_profiles, :employee_w4_elections)
            .preload(:employee_wage_rate_versions, :employee_compensation_changes)
          employees = employees.page(params[:page]).per(params[:per_page] || 25)
          @listing = true
          @new_hire_states = NewHireApprovalState.for(employees.to_a) unless EmployeeContactProjection.requested?(params)
          load_last_paid_dates(employees.to_a) if last_paid_requested?

          render json: {
            data: employees.map do |e|
              next EmployeeContactProjection.call(e, context: contact_context) if EmployeeContactProjection.requested?(params)

              serialize_employee(e, include_department: true, contact_context: contact_context)
            end,
            meta: pagination_meta(employees).merge(needs_contact_details_count: needs_contact_details_count,
              **(not_paid ? { not_paid_recently_count: not_paid.count } : {}))
          }
        end

        # GET /api/v1/admin/employees/:id
        def show
          # Let the effective-date selectors and the history use the same rows.
          ActiveRecord::Associations::Preloader.new(records: [ @employee ], associations: {
            employee_w4_elections: :created_by, employee_retirement_elections: :created_by
          }).call
          contact_context = EmployeeContactValidator.contact_details_context(company: current_company)
          employee = serialize_employee(
            @employee,
            include_department: true,
            include_classification_history: true,
            include_lifecycle: true,
            include_w4_history: true,
            include_retirement_history: true,
            include_configuration_review_history: true,
            include_document_readiness: true,
            include_compensation_history: true,
            include_delivery_consents: true,
            contact_context: contact_context
          )
          render json: { data: employee }
        end

        # POST /api/v1/admin/employees/:id/reveal_tax_id
        # The only employee answer with a full Social Security number or EIN,
        # for anyone who can open the person. Who looked is saved first; if it
        # can't be, the number isn't sent (503).
        def reveal_tax_id
          response.headers["Cache-Control"] = "no-store"
          field = params[:field].to_s
          label = REVEALABLE_TAX_IDS[field]
          return render json: { error: "Choose which number to show" }, status: :unprocessable_entity unless label

          tax_id = field == "ssn" ? @employee.ssn_encrypted : @employee.contractor_ein
          return render json: { error: "No #{label} is saved for this person" }, status: :not_found if tax_id.blank?
          if Current.clerk_sign_in_as && !Current.clerk_sign_in_as.names_person_for?(current_company.organization_id)
            return render json: { error: "Sign in as yourself to see this number, so the record shows who looked." }, status: :forbidden
          end
          return unless record_tax_id_reveal(field)

          render json: { data: { field: field, tax_id: tax_id } }
        end

        # POST /api/v1/admin/employees
        def create
          return if default_amount_text_refusal
          w4_intake = W4IntakeCoordinator.new(company: current_company, actor: current_user, attributes: employee_params.to_h)
          attributes = w4_intake.employee_attributes
          validate_legacy_recurring_components!(nil, attributes)
          attributes[:pay_frequency] = current_company.pay_frequency unless attributes.key?(:pay_frequency)
          @employee = Employee.new(attributes.merge(company_id: current_company_id))
          @employee.check_duplicate_contractor_tin = true
          require_ssn_confirmation!(@employee)

          Employee.transaction do
            current_company.lock!
            revalidate_current_company_write_access!
            apply_contact_changes!(attributes, creation: true)
            @employee.assign_attributes(attributes.slice(:email, :phone, :contact_source))

            w4_intake.prepare_create!(@employee)

            EmployeeIntakePolicy.prepare!(@employee, actor: current_user)
            @employee.save!
            EmployeeContactValidator.record_same_person_confirmation_audit!(
              employee: @employee,
              result: @contact_validation_result,
              actor: current_user,
              company: current_company,
              ip_address: request.remote_ip,
              user_agent: request.user_agent,
              request_id: request.request_id
            )
            if params.dig(:employee, :wage_rates).present?
              initial_wage_rates = params.require(:employee).permit(wage_rates: [ :label, :rate, :is_primary, :active ])
              EmployeeCompensationChangeService.new(
                employee: @employee, actor: current_user, source: "staff",
                wage_rates: initial_wage_rates.fetch(:wage_rates).map(&:to_h)
              ).call!
            end
            w4_intake.complete_create!(@employee)
            EmployeeDocumentReadiness.seed_new_hire!(employee: @employee, actor: current_user)
          end

          contact_context = EmployeeContactValidator.contact_details_context(company: current_company)
          render json: {
            data: serialize_employee(
              @employee,
              include_w4_history: true,
              include_document_readiness: true,
              include_compensation_history: true,
              include_delivery_consents: true,
              contact_context: contact_context
            ),
            contact_warnings: @contact_validation_result&.warnings || []
          }, status: :created
        rescue EmployeeContactValidator::ValidationError => e
          render_contact_validation_error!(e, employee: @employee)
        rescue EmployeeContactChanges::EmailChangeLocked
          render_login_email_cooldown!
        rescue ActiveRecord::RecordInvalid => e
          expired_incomplete_entry = @employee&.new_record? && EmployeeIntakePolicy.expired?(current_company) &&
            EmployeeIntakePolicy.missing_fields(@employee).any?
          render json: {
            error: expired_incomplete_entry ? "Incomplete employee entry has expired. Complete the required fields or ask an organization administrator to renew access. Your entered information has not been saved." : "Validation failed",
            code: expired_incomplete_entry ? "employee_intake_expired" : nil,
            details: e.record.errors.messages
          }, status: :unprocessable_entity
        rescue EmployeeCompensationChangeService::Error => e
          render_compensation_change_error(e)
        rescue W4PaperEntryService::Error => e
          render json: { error: "Validation failed", details: { e.field => [ e.message ] } }, status: :unprocessable_entity
        rescue ModuleSwitch::Off => e
          render json: { error: e.message, code: "module_switched_off" }, status: :not_found
        rescue EmployeeW4ElectionChangeService::Error => e
          render json: { error: "Validation failed", details: { w4_effective_on: [ e.message ] } }, status: :unprocessable_entity
        rescue LegacyRecurringComponentGuard::Error => e
          render json: { error: "Validation failed", details: { payroll_components: [ e.message ] } }, status: :unprocessable_entity
        end

        def cancel_scheduled_compensation
          compensation = params.require(:employee).permit(:compensation_effective_on, :compensation_change_reason, :compensation_revision)
          Employee.transaction do
            current_company.lock!
            revalidate_current_company_write_access!
            EmployeeCompensationChangeService.new(
              employee: @employee, actor: current_user, source: "staff", cancel: true,
              effective_on: compensation[:compensation_effective_on],
              reason: compensation[:compensation_change_reason], expected_revision: compensation[:compensation_revision]
            ).call!
          end
          render json: { data: serialize_employee(@employee, include_compensation_history: true) }
        rescue EmployeeCompensationChangeService::Error => e
          render_compensation_change_error(e)
        end

        # PATCH /api/v1/admin/employees/:id
        def update
          return if default_amount_text_refusal(@employee)
          # The raw nested keys too: compensation_change_params reads pay fields
          # that employee_params leaves out.
          blocked = W9IntakeContractors.engage_only_fields(@employee,
            employee_params.to_h.keys + params.keys + params.require(:employee).keys)
          return render json: W9IntakeContractors.engage_first_payload(blocked), status: :unprocessable_entity if blocked.any?

          w4_intake = W4IntakeCoordinator.new(company: current_company, actor: current_user, attributes: employee_params.to_h)
          attributes = w4_intake.employee_attributes
          # Said here because a contractor still waiting on a W-9 skips the model's own check.
          if attributes.key?(:contractor_ein) && attributes[:contractor_ein].nil? && (attributes[:contractor_type] || @employee.contractor_type) == "business"
            return render json: { error: "Validation failed", details: { contractor_ein: [ "can't be removed from a business. Enter the right one instead." ] } },
              status: :unprocessable_entity
          end
          compensation = compensation_change_params
          validate_legacy_recurring_components!(@employee, attributes)
          require_ssn_confirmation!(@employee) if params.dig(:employee, :ssn).present? && params.dig(:employee, :ssn).to_s.gsub(/\D/, "") != @employee.ssn_digits

          Employee.transaction do
            current_company.lock!
            revalidate_current_company_write_access!
            @employee.lock!
            EmployeeContactRevisionGuard.check!(
              employee: @employee,
              row_revision: row_revision_param,
              submitted_attrs: attributes.merge(w4_intake.profile_attributes),
              baseline_values: baseline_values_param
            )
            if attributes.key?(:payment_delivery_method)
              @payment_default_service = EmployeePaymentDefaultService.new(
                employee: @employee, method: attributes.delete(:payment_delivery_method),
                actor: current_user, ip_address: request.remote_ip, record_audit: false
              )
              @payment_default_service.call
            end
            requested_pay_rate = attributes.key?(:pay_rate) ? attributes.delete(:pay_rate) : EmployeeCompensationChangeService::UNCHANGED
            basis = attributes.extract!(*EmployeeCompensationChangeService::BASIS_ATTRIBUTES.map(&:to_sym))
            apply_contact_changes!(attributes, creation: false)
            w4_intake.prepare_update!(@employee, employee_attributes: attributes)
            @employee.check_duplicate_contractor_tin = true
            @employee.save!
            EmployeeChangeRequest.supersede_pending_address!(employee: @employee, actor: current_user, changed_fields: @employee.saved_changes.keys)
            EmployeeContactValidator.record_same_person_confirmation_audit!(
              employee: @employee,
              result: @contact_validation_result,
              actor: current_user,
              company: current_company,
              ip_address: request.remote_ip,
              user_agent: request.user_agent,
              request_id: request.request_id
            )
            @compensation_result = EmployeeCompensationChangeService.new(
              employee: @employee,
              actor: current_user,
              source: "staff",
              reason: compensation[:reason],
              effective_on: compensation[:effective_on],
              historical_correction: compensation[:historical_correction],
              acknowledged_payroll_ids: compensation[:acknowledged_payroll_ids],
              pay_rate: requested_pay_rate,
              basis: basis,
              expected_revision: compensation[:revision],
              wage_rates: compensation[:wage_rates],
              wage_rate_edits: compensation[:wage_rate_edits],
              replace_missing_wage_rates: !compensation[:wage_rates].nil?
            ).call!
            @paper_w4_result = w4_intake.complete_update!(@employee)
          end

          contact_context = EmployeeContactValidator.contact_details_context(company: current_company)
          # The Contact details grid asks for a contact-only record.
          data = if EmployeeContactProjection.requested?(params)
            EmployeeContactProjection.call(@employee, context: contact_context)
          else
            serialize_employee(@employee, include_w4_history: true, include_compensation_history: true, contact_context: contact_context)
          end
          render json: {
            data: data,
            payment_method_review: { reapproval_pay_period_ids: @payment_default_service&.reapproval_pay_period_ids || [] },
            **(@paper_w4_result.is_a?(EmployeeChangeRequest) ? { w4_paper_status: "rejected" } : {}),
            compensation_warnings: @compensation_result&.warnings || [],
            contact_warnings: @contact_validation_result&.warnings || []
          }
        rescue EmployeeContactRevisionGuard::ConflictError => e
          contact_context = EmployeeContactValidator.contact_details_context(company: current_company)
          render json: {
            error: e.message,
            code: "contact_revision_conflict",
            conflicting_fields: e.conflicting_fields,
            contact_revision: e.employee.contact_revision,
            current_values: e.current_values,
            data: if EmployeeContactProjection.requested?(params)
                    EmployeeContactProjection.call(e.employee, context: contact_context)
                  else
                    serialize_employee(e.employee, contact_context: contact_context)
                  end
          }, status: :conflict
        rescue EmployeeContactValidator::ValidationError => e
          render_contact_validation_error!(e, employee: @employee)
        rescue EmployeeContactChanges::EmailChangeLocked
          render_login_email_cooldown!
        rescue ActiveRecord::RecordInvalid => e
          render json: {
            error: "Validation failed",
            details: e.record.errors.messages
          }, status: :unprocessable_entity
        rescue W4PaperEntryService::Error => e
          render json: { error: "Validation failed", details: { e.field => [ e.message ] } }, status: :unprocessable_entity
        rescue ModuleSwitch::Off => e
          render json: { error: e.message, code: "module_switched_off" }, status: :not_found
        rescue EmployeeW4ElectionChangeService::Error => e
          render json: { error: "Validation failed", details: { w4_change_reason: [ e.message ] } }, status: :unprocessable_entity
        rescue EmployeeCompensationChangeService::Error => e
          render_compensation_change_error(e)
        rescue PayrollReview::RevisionService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue LegacyRecurringComponentGuard::Error => e
          render json: { error: "Validation failed", details: { payroll_components: [ e.message ] } }, status: :unprocessable_entity
        end

        # DELETE /api/v1/admin/employees/:id
        def destroy
          render json: {
            error: "Use the termination workflow so the effective date and audit history are recorded"
          }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/employees/:id/terminate
        def terminate
          transition_status { EmployeeStatusTransitionService.terminate!(employee: @employee, actor: current_user, attributes: termination_params) }
        end

        # POST /api/v1/admin/employees/:id/deactivate
        def deactivate
          transition_status do
            EmployeeStatusTransitionService.deactivate!(
              employee: @employee, actor: current_user,
              attributes: params.require(:deactivation).permit(:effective_date, :reason_category, :internal_notes)
            )
          end
        end

        # POST /api/v1/admin/employees/:id/reactivate
        def reactivate
          transition_status { EmployeeStatusTransitionService.reactivate!(employee: @employee, actor: current_user, attributes: reactivation_params) }
        end

        # POST /api/v1/admin/employees/:id/transition_tax_classification
        def transition_tax_classification
          result = EmployeeClassificationTransitionService.new(
            employee: @employee,
            attributes: classification_transition_params,
            actor: current_user
          ).call

          render json: {
            data: serialize_employee(
              result.new_employee,
              include_classification_history: true
            ),
            previous_employee: employee_link_summary(result.previous_employee),
            contact_notices: result.contact_notices,
            message: "New worker record created; historical payroll remains on the prior record"
          }, status: :created
        rescue EmployeeClassificationTransitionService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue EmployeeContactValidator::ValidationError => e
          render_contact_validation_error!(e, employee: @employee)
        rescue ActiveRecord::RecordInvalid => e
          render json: {
            error: "Validation failed",
            details: e.record.errors.messages
          }, status: :unprocessable_entity
        end

        def review_intake_exception
          EmployeeIntakeExceptionReviewService.call!(employee: @employee, actor: current_user,
            attributes: params.require(:intake_exception).permit(:follow_up_due_on, :payroll_eligible_from,
              :confirm_payroll_setup, :reason, :acknowledge_default_withholding))
          render json: {
            data: serialize_employee(
              @employee.reload,
              include_w4_history: true,
              include_document_readiness: true,
              include_delivery_consents: true
            )
          }
        rescue EmployeeIntakeExceptionReviewService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { error: "Validation failed", details: e.record.errors.messages }, status: :unprocessable_entity
        end

        def resolve_configuration_review_item
          EmployeeConfigurationReviewService.new(employee: @employee, actor: current_user).resolve!(
            code: params.require(:code),
            resolution_note: params.fetch(:resolution_note, ""),
            source_reference: params[:source_reference],
            effective_on: params[:effective_on],
            acknowledgement: params.require(:acknowledgement)
          )
          render json: {
            data: serialize_employee(
              @employee.reload,
              include_department: true,
              include_classification_history: true,
              include_lifecycle: true,
              include_w4_history: true,
              include_configuration_review_history: true,
              include_delivery_consents: true
            )
          }
        rescue EmployeeConfigurationReviewService::NotAuthorized => e
          render json: { error: e.message }, status: :forbidden
        rescue ActionController::ParameterMissing, EmployeeConfigurationReviewService::InvalidResolution,
               ActiveRecord::RecordInvalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        def record_tax_id_reveal(field)
          AuditLog.record!(
            user: current_user,
            company_id: @employee.company_id,
            action: "employees#reveal_tax_id",
            record_type: "employees",
            record_id: @employee.id,
            subject_name: @employee.full_name,
            metadata: { revealed_field: field },
            ip_address: request.remote_ip,
            user_agent: request.user_agent,
            request_id: request.request_id,
            event_category: "security"
          )
        rescue StandardError => error
          AuditLogFailure.report(error, doing: "Recording who viewed a tax ID", action: "employees#reveal_tax_id")
          render json: { error: "The number can't be shown because the view couldn't be recorded. Try again." }, status: :service_unavailable
          nil
        end

        def audit_record
          @employee
        end

        def audit_record_metadata(_record)
          return {} unless @contact_validation_result&.same_person_confirmed?

          {
            same_person_email_confirmed: true,
            confirmed_login_user_id: @contact_validation_result.matched_login_user&.id
          }
        end

        def audit_record_changes
          saved_changes = AuditRecordSnapshot.changes_for(@employee)
          return saved_changes unless @employee_audit_before_values

          snapshot_changes = AuditRecordSnapshot.changes_from(@employee, @employee_audit_before_values)
          redacted_fields = saved_changes[:redacted_fields]
          snapshot_changes.merge(
            changed_fields: (snapshot_changes[:changed_fields] | redacted_fields).sort,
            redacted_fields: redacted_fields
          )
        end

        # Status changes recheck the operator's client access under the company
        # lock, as profile edits do, because accountants can now reach them.
        def transition_status
          Employee.transaction do
            @employee.company.lock!
            revalidate_current_company_write_access!(company: @employee.company)
            # Rehiring a terminated worker is client configuration, including
            # in test workspaces where operators may otherwise change status.
            if action_name == "reactivate" && @employee.reload.status == "terminated" &&
                !TestWorkspaceAccessPolicy.allowed?(user: current_user, company: @employee.company,
                  request_method: request.request_method, capability: :manage_client_configuration)
              raise EmployeeStatusTransitionService::Forbidden, "A manager or admin can rehire a terminated worker"
            end
            yield
          end
          render json: { data: serialize_employee(@employee.reload, include_lifecycle: true) }
        rescue EmployeeStatusTransitionService::Forbidden => e
          render json: { error: e.message }, status: :forbidden
        rescue EmployeeStatusTransitionService::Error => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        def render_compensation_change_error(error)
          if error.is_a?(EmployeeCompensationChangeService::PayrollTimingConfirmationRequired)
            return render json: { error: error.message, code: "payroll_timing_confirmation_required",
              effective_dates: error.effective_dates }, status: :conflict
          end

          conflict = error.is_a?(EmployeeCompensationChangeService::ConflictError)
          locked = error.is_a?(EmployeeCompensationChangeService::LockedPeriodError)
          render json: {
            error: error.message,
            code: conflict ? "compensation_conflict" : locked ? "compensation_locked_period" : "compensation_change_invalid",
            locked_through: EmployeeCompensationChangeService.locked_through(@employee),
            details: { compensation_effective_on: [ error.message ] }
          }, status: conflict ? :conflict : :unprocessable_entity
        end

        def set_employee
          @employee = Employee.find_by(id: params[:id], company_id: current_company_id)
          if @employee
            @employee_audit_before_values = AuditRecordSnapshot.values_for(@employee)
            return
          end

          render json: { error: "Employee not found" }, status: :not_found
        end

        def validate_department_scope!
          department_id = params.dig(:employee, :department_id)
          return if department_id.blank?
          return if Department.exists?(id: department_id, company_id: current_company_id)

          render json: {
            error: "Validation failed",
            details: { department_id: [ "does not belong to this company" ] }
          }, status: :unprocessable_entity
        end

        def validate_employee_company_context!
          requested_ids = [ params[:company_id], params.dig(:employee, :company_id) ].compact
          return if requested_ids.all? { |id| id.to_s.match?(/\A[1-9]\d*\z/) && id.to_i == current_company_id }

          render json: {
            error: "The employee form belongs to a different client. Your changes were not saved. Reopen the form for the intended client.",
            code: "company_context_mismatch"
          }, status: :conflict
        end

        def employee_params
          params.require(:employee).permit(
            :first_name,
            :middle_name,
            :name_suffix,
            :last_name,
            :email,
            :ssn,
            :date_of_birth,
            :hire_date,
            :department_id,
            :job_title,
            :employment_type,
            :salary_type,
            :pay_rate,
            :pay_frequency,
            :payment_delivery_method,
            :filing_status,
            :allowances,
            :additional_withholding,
            :w4_dependent_credit,
            :w4_step2_multiple_jobs,
            :w4_step4a_other_income,
            :w4_step4b_deductions,
            :w4_form_version,
            :w4_signed_on,
            :w4_source_reference,
            :w4_effective_on,
            :w4_change_reason,
            :w4_election_received,
            :w4_paper_entry,
            :received_on,
            :withholding_exempt,
            :exempt_tax_year,
            :nonresident_alien,
            :w4_original_holder,
            :w4_original_location,
            :w4_corrects_election_id,
            :retirement_rate,
            :roth_retirement_rate,
            :employer_retirement_match_rate,
            :employer_roth_match_rate,
            :business_name,
            :contractor_ein,
            :remove_contractor_ein,
            :contractor_type,
            :contractor_pay_type,
            :w9_on_file,
            :address_line1,
            :address_line2,
            :ssa_address_line1,
            :ssa_address_line2,
            :city,
            :state,
            :zip,
            :phone,
            default_custom_earnings: [ :label, :amount ],
            default_payroll_adjustments: [ :label, :amount, :treatment, :notes, :active ]
          ).tap do |permitted|
            if permitted.key?(:default_custom_earnings)
              permitted[:default_custom_earnings] = normalize_custom_earnings(permitted[:default_custom_earnings])
            end

            if permitted.key?(:default_payroll_adjustments)
              permitted[:default_payroll_adjustments] = Employee.normalize_payroll_adjustments(permitted[:default_payroll_adjustments])
            end

            if permitted[:ssn].present?
              permitted[:ssn_encrypted] = permitted.delete(:ssn)
            else
              permitted.delete(:ssn)
            end
            # Answers carry only the last four, so a blank EIN box means "not
            # touched". Only remove_contractor_ein clears the saved number.
            remove_ein = ActiveModel::Type::Boolean.new.cast(permitted.delete(:remove_contractor_ein))
            if permitted[:contractor_ein].blank?
              remove_ein ? permitted[:contractor_ein] = nil : permitted.delete(:contractor_ein)
            end
          end
        end

        # Read-only pay rate history (M3-4) and the dates the editor offers.
        def serialize_compensation_history(employee)
          today = PayrollBusinessClock.today
          options = EmployeeCompensationChangeService.effective_date_options(employee)
          status = lambda do |version|
            if version.effective_on > today then "scheduled"
            elsif version.covers?(today) then "current"
            else "past"
            end
          end
          shared = lambda do |version|
            { id: version.id, effective_on: version.effective_on, ends_on: version.ends_on, reason: version.reason,
              source: version.source, historical_correction: version.historical_correction,
              created_by_name: version.created_by&.name, status: status.call(version) }
          end
          {
            revision: EmployeeCompensationChangeService.revision(employee),
            can_correct: StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: employee.company),
            effective_dates: options,
            pay_rate_changes: employee.employee_compensation_changes.includes(:created_by).chronological.reverse.map do |change|
              shared.call(change).merge(change.snapshot.symbolize_keys)
            end,
            wage_rate_versions: employee.employee_wage_rate_versions.includes(:created_by).order(effective_on: :desc, id: :desc).map do |version|
              shared.call(version).merge(employee_wage_rate_id: version.employee_wage_rate_id).merge(version.snapshot.symbolize_keys)
            end
          }
        end

        # The effective date, reason and wage-rate list for a pay change. The
        # wage-rate list is the full set of active rates the editor shows; it
        # is applied only alongside compensation_effective_on, because older
        # editors sent the list here but saved it through the wage-rate API.
        def compensation_change_params
          compensation = params.fetch(:employee, {}).permit(
            :compensation_effective_on, :compensation_change_reason, :compensation_historical_correction, :compensation_revision,
            wage_rates: [ :id, :label, :rate, :is_primary, :active ],
            compensation_acknowledged_payroll_ids: [],
            compensation_wage_rate_edits: [ :id, :label, :rate, :is_primary, :active, :remove ]
          )
          {
            effective_on: compensation[:compensation_effective_on].presence,
            reason: compensation[:compensation_change_reason],
            revision: compensation[:compensation_revision],
            acknowledged_payroll_ids: compensation[:compensation_acknowledged_payroll_ids],
            wage_rate_edits: Array(compensation[:compensation_wage_rate_edits]).map(&:to_h),
            historical_correction: compensation[:compensation_historical_correction],
            wage_rates: params[:employee].respond_to?(:key?) && params[:employee].key?(:compensation_effective_on) &&
              params[:employee].key?(:wage_rates) ? Array(compensation[:wage_rates]).map(&:to_h) : nil
          }
        end

        def validate_legacy_recurring_components!(employee, attributes)
          options = {}
          options[:payroll_adjustments] = attributes[:default_payroll_adjustments] if attributes.key?(:default_payroll_adjustments)
          options[:custom_earnings] = attributes[:default_custom_earnings] if attributes.key?(:default_custom_earnings)
          LegacyRecurringComponentGuard.validate!(employee: employee, **options)
        end

        def classification_transition_params
          params.require(:transition).permit(
            :employment_type,
            :effective_date,
            :reason,
            :pay_rate,
            :pay_frequency,
            :salary_type,
            :filing_status,
            :ssn,
            :ssn_confirmation,
            :contractor_type,
            :contractor_pay_type,
            :business_name,
            :contractor_ein,
            :email,
            :phone,
            :confirm_same_person_email
          )
        end

        def confirm_same_person_email_param
          raw = params.key?(:confirm_same_person_email) ? params[:confirm_same_person_email] : params.dig(:employee, :confirm_same_person_email)
          ActiveModel::Type::Boolean.new.cast(raw) == true
        end

        def row_revision_param
          params[:row_revision].presence ||
            params[:contact_revision].presence ||
            params[:expected_updated_at].presence ||
            params.dig(:employee, :row_revision).presence ||
            params.dig(:employee, :contact_revision).presence ||
            params.dig(:employee, :expected_updated_at).presence
        end

        def baseline_values_param
          raw = params[:baseline_values] || params.dig(:employee, :baseline_values)
          return nil unless raw.respond_to?(:permit)

          raw.permit(*EmployeeContactValidator::CONTACT_FIELDS, :first_name, :middle_name, :name_suffix, :last_name, :job_title).to_h
        end

        def needs_contact_details_filter_active?
          ActiveModel::Type::Boolean.new.cast(params[:needs_contact_details]) == true ||
            params[:contact_status] == "needs_contact_details"
        end

        def apply_contact_changes!(attributes, creation:)
          contact = EmployeeContactChanges.new(
            employee: @employee, attributes: attributes, company: current_company, actor: current_user,
            source: "staff", confirm_same_person_email: confirm_same_person_email_param, creation: creation,
            email_locked: contact_email_submitted_in_request? && login_email_cooldown_active?
          ).apply!
          @contact_validation_result = contact.validation
          attributes[:contact_source] = contact.contact_source if contact.contact_source
        end

        def termination_params
          params.require(:termination).permit(
            :effective_date,
            :last_worked_on,
            :reason_category,
            :internal_notes
          )
        end

        def reactivation_params
          params.require(:reactivation).permit(:effective_date, :internal_notes)
        end

        def require_ssn_confirmation!(employee)
          employee.require_ssn_confirmation = true
          employee.ssn_confirmation = params.require(:employee).permit(:ssn_confirmation)[:ssn_confirmation]
        end

        def apply_filters(scope, any_status: false)
          scope = scope.intake_incomplete if params[:intake_status] == "incomplete"
          # Pre-engagement contractors (onboarding spec v5 §3.1) are hidden unless
          # asked for: w9_intake=include shows them too, w9_intake=only shows just them.
          scope = case any_status ? "include" : params[:w9_intake].to_s
          when "only" then scope.w9_intake
          when "include" then scope
          else scope.not_w9_intake
          end
          scope = scope.where(department_id: params[:department_id]) if params[:department_id].present?
          scope = scope.where(status: params[:status]) if params[:status].present? && !any_status
          scope = scope.where(employment_type: params[:employment_type]) if params[:employment_type].present?
          if params[:configuration_review_status].present?
            allowed_status = params[:configuration_review_status].presence_in(Employee::CONFIGURATION_REVIEW_STATUSES)
            scope = scope.where(configuration_review_status: allowed_status) if allowed_status
          end
          if params[:search].present?
            tokens = params[:search].to_s.strip.split(/\s+/).map do |token|
              "%#{ActiveRecord::Base.sanitize_sql_like(token)}%"
            end

            tokens.each do |token|
              scope = scope.where(
                "first_name ILIKE :q OR last_name ILIKE :q OR email ILIKE :q OR CONCAT_WS(' ', first_name, last_name) ILIKE :q",
                q: token
              )
            end
          end
          scope
        end

        def apply_sort(scope)
          sort_by = params[:sort_by].presence_in(%w[name department rate status last_paid]) || "name"
          sort_direction = params[:sort_direction].to_s.downcase == "desc" ? :desc : :asc

          if params[:group_by] == "employment_type"
            scope = scope.order(employment_type: :asc)
          end

          case sort_by
          when "department"
            scope.left_joins(:department).order(
              Arel.sql("departments.name IS NULL ASC"),
              department_sort_clause(sort_direction),
              employee_name_sort_clauses(:asc)
            )
          when "rate"
            scope.order(pay_rate: sort_direction, last_name: :asc, first_name: :asc)
          when "status"
            scope.order(status: sort_direction, last_name: :asc, first_name: :asc)
          when "last_paid"
            EmployeeLastPaid.order(scope, sort_direction, company_id: current_company_id).order(employee_name_sort_clauses(:asc))
          else
            scope.order(employee_name_sort_clauses(sort_direction))
          end
        end

        def employee_name_sort_clauses(direction)
          { last_name: direction, first_name: direction }
        end

        def department_sort_clause(direction)
          direction == :desc ? Arel.sql("departments.name DESC") : Arel.sql("departments.name ASC")
        end

        def pagination_meta(collection)
          {
            current_page: collection.current_page,
            total_pages: collection.total_pages,
            total_count: collection.total_count,
            per_page: collection.limit_value
          }
        end

        def can_review_employee_intake?
          return @can_review_employee_intake if defined?(@can_review_employee_intake)

          @can_review_employee_intake = StaffRolePolicy.allowed?(current_user, :manage_client_configuration, company: current_company)
        end

        def parse_bounded_period_rates_on(value)
          text = value.to_s.strip
          return nil unless text.match?(/\A\d{4}-\d{2}-\d{2}\z/)

          parsed = Date.iso8601(text)
          today = PayrollBusinessClock.today
          return nil unless parsed.between?(today - 10.years, today + 2.years)

          matches_period = PayPeriod.where(company_id: current_company_id, end_date: parsed).exists? ||
            PayrollSubmissions::Catalog.new(company: current_company).entries.any? { |entry| entry.end_date == parsed }
          matches_period ? parsed : nil
        rescue ArgumentError, Date::Error
          nil
        end

        def serialize_employee(
          employee,
          include_department: false,
          include_classification_history: false,
          include_lifecycle: false,
          include_w4_history: false,
          include_retirement_history: false,
          include_configuration_review_history: false,
          include_document_readiness: false,
          include_compensation_history: false,
          include_delivery_consents: false,
          contact_context: nil
        )
          data = employee.as_json(
            except: [ :intake_exception, :ssn_encrypted, :contractor_ein, :bank_account_number_encrypted, :bank_routing_number_encrypted ]
          )
          data["new_hire_approval_state"] = @new_hire_states ? @new_hire_states[employee.id] : NewHireApprovalState.of(employee)
          # One person's page (show, and every action that returns the person); not lists.
          data["last_worked_on"] = employee.separation_last_worked_on&.iso8601 unless @listing
          data.merge!(last_paid_field(employee))
          data["contact_revision"] = employee.contact_revision
          data["contact_details_status"] = EmployeeContactValidator.contact_details_status(employee, context: contact_context)
          data["intake_readiness"] = EmployeeIntakePolicy.summary(employee).merge(can_review: can_review_employee_intake?)
          # Last four only, whatever the request asks. reveal_tax_id sends the rest.
          data["ssn_last_four"] = employee.ssn_last_four
          data["contractor_ein_last_four"] = employee.contractor_ein.to_s.gsub(/\D/, "").last(4).presence
          data["tax_classification"] = employee.tax_classification
          current_profile = if employee.association(:employee_work_profiles).loaded?
            employee.employee_work_profiles.find { |profile| profile.ends_on.nil? }
          else
            employee.employee_work_profiles.find_by(ends_on: nil)
          end
          data["current_work_profile"] = serialize_work_profile(current_profile)
          rates_on = @rates_on || PayrollBusinessClock.today
          data.merge!(EmployeeCompensationChangeService.snapshot(employee, rates_on).as_json)
          data["wage_rates"] = employee.wage_rates_on(rates_on).map do |rate|
            {
              id: rate.id,
              employee_id: rate.employee_id,
              label: rate.label,
              rate: rate.rate,
              is_primary: rate.is_primary,
              active: rate.active
            }
          end

          if include_department && employee.department
            data["department"] = {
              id: employee.department.id,
              name: employee.department.name
            }
          end

          if include_classification_history
            data["classification_history"] = {
              previous_employee: employee_link_summary(employee.previous_employee),
              next_employee: employee_link_summary(employee.next_employee)
            }
          end

          if include_lifecycle
            data["open_pay_runs"] = EmployeeStatusTransitionService.open_run_groups(
              employee, effective_date: params[:status_effective_date].presence || PayrollBusinessClock.today
            ).flat_map do |action, runs|
              runs.map { |run| { id: run.id, status: run.status, start_date: run.start_date, end_date: run.end_date, action: action } }
            end
            data["status_history"] = employee.employee_status_events.preload(:actor).order(effective_date: :desc, id: :desc).map do |event|
              serialize_status_event(event)
            end
          end

          if include_compensation_history
            data["compensation_history"] = serialize_compensation_history(employee)
            data.merge!(minimum_wage_context(employee))
          end

          if include_w4_history
            elections = election_history(employee.employee_w4_elections)
            latest_election = elections.first
            data.merge!(latest_election.profile_attributes.stringify_keys) if latest_election
            data["w4_elections"] = elections.map { |election| serialize_w4_election(election) }
            data["current_w4_election"] = serialize_w4_election(employee.w4_election_on(PayrollBusinessClock.today))
            data["upcoming_w4_election"] = serialize_w4_election(upcoming_w4_election(employee, elections))
            # A W-4 the worker sent that staff haven't applied: the overview
            # shows the current election with "W-4 received, not yet applied".
            pending_w4 = EmployeeChangeRequest.w4.pending.where(company_id: employee.company_id, employee_id: employee.id)
              .order(created_at: :desc, id: :desc).first
            data["pending_w4_review"] = pending_w4 && {
              "id" => pending_w4.id,
              "received_on" => (pending_w4.proposed_changes["received_on"].presence || PayrollBusinessClock.date_for(pending_w4.created_at).iso8601)
            }
            if ModuleSwitch.on?(employee.company, W4PaperEntryService::KEY)
              data["w4_digital_enabled"] = true
              data["w4_editions"] = W4PaperEntryService.editions_payload
            end
          end

          if include_retirement_history
            elections = election_history(employee.employee_retirement_elections)
            data["retirement_elections"] = elections.map { |election| serialize_retirement_election(election) }
            data["current_retirement_election"] = serialize_retirement_election(employee.retirement_election_on(PayrollBusinessClock.today))
            data["upcoming_retirement_election"] = serialize_retirement_election(
              elections.select { |election| election.effective_on > PayrollBusinessClock.today }.min_by { |election| [ election.effective_on, election.id ] }
            )
          end

          if include_configuration_review_history
            data["configuration_review_resolutions"] = employee.employee_configuration_review_resolutions
              .order(reviewed_at: :desc, id: :desc).map do |resolution|
                resolution.as_json(except: [ :company_id, :employee_id, :reviewed_by_id ]).merge(
                  "reviewed_by_name" => resolution.reviewed_by_name
                )
              end
          end

          if include_document_readiness
            data["document_readiness"] = EmployeeDocumentReadiness.summary(employee)
          end

          if include_delivery_consents
            data["delivery_consents"] = DeliveryConsents::StaffSummary.for(employee)
          end

          data
        end

        def election_history(elections)
          return elections.includes(:created_by).recent_first.to_a unless action_name == "show"

          elections.sort_by { |row| [ row.effective_on, row.created_at, row.id ] }.reverse
        end

        # The election payroll will use on the next date one starts. A same-date
        # correction supersedes the earlier row, so ask payroll's own lookup and
        # fall back to its ordering (latest created) when a letter governs instead.
        def upcoming_w4_election(employee, elections)
          upcoming = elections.select { |election| election.effective_on > PayrollBusinessClock.today }
          next_date = upcoming.map(&:effective_on).min
          return nil unless next_date

          governing = employee.w4_election_on(next_date)
          return governing if governing.is_a?(EmployeeW4Election) && governing.effective_on == next_date

          upcoming.select { |election| election.effective_on == next_date }
            .max_by { |election| [ election.created_at, election.id ] }
        end

        def serialize_w4_election(election)
          return nil unless election

          election.as_json(except: [ :created_by_id ]).merge(
            "created_by_name" => election.created_by&.name
          )
        end

        def serialize_retirement_election(election)
          return nil unless election

          election.as_json(except: [ :created_by_id ]).merge(
            "created_by_name" => election.created_by&.name
          )
        end

        def serialize_work_profile(profile)
          return nil unless profile

          profile.as_json(except: [ :notes ]).merge(
            "notes" => StaffRolePolicy.can_view_restricted_lifecycle_notes?(current_user) ? profile.notes : nil
          )
        end

        def serialize_status_event(event)
          event.as_json(except: [ :internal_notes ]).merge(
            "actor_name" => event.actor&.name,
            "internal_notes" => StaffRolePolicy.can_view_restricted_lifecycle_notes?(current_user) ? event.internal_notes : nil
          )
        end

        def employee_link_summary(employee)
          return nil unless employee

          {
            id: employee.id,
            name: employee.display_name,
            employment_type: employee.employment_type,
            tax_classification: employee.tax_classification,
            status: employee.status,
            hire_date: employee.hire_date,
            termination_date: employee.termination_date
          }
        end

        # Usual-pay lines whose amount isn't a number ("500abc", "1,000") were
        # dropped without a word: refuse them, naming the person and the text.
        def default_amount_text_refusal(employee = nil)
          typed = PayrollAmountText.plain(params[:employee])
          person = employee&.full_name || typed.values_at("first_name", "last_name").compact.join(" ")
          message = PayrollAmountText.first_message(typed, PayrollAmountText::DEFAULT_LISTS, person: person)
          render json: { error: message, errors: [ message ] }, status: :unprocessable_entity if message
          message
        end

        def normalize_custom_earnings(entries)
          Array(entries).filter_map do |entry|
            label = entry[:label].to_s.strip
            amount = BigDecimal(entry[:amount].to_s)
            next if label.blank? || amount <= 0 || !amount.finite?

            { "label" => label, "amount" => amount.round(2).to_f }
          rescue ArgumentError, FloatDomainError
            nil
          end
        end
      end
    end
  end
end
