# frozen_string_literal: true

module Api
  module V1
    module Admin
      class EmployeeLoansController < BaseController
        before_action :set_loan, only: [ :show, :update, :destroy, :record_payment, :record_addition, :mark_paid_off, :undo_paid_off, :suspend, :reactivate, :stop,
          :loan_schedule, :waive_scheduled_carry ]

        # GET /api/v1/admin/employee_loans
        def index
          loans = EmployeeLoan.where(company_id: current_company_id)
            .joins(:employee)
            .includes(:employee, :deduction_type, :created_by, :stopped_by, loan_transactions: :recorded_by)

          loans = loans.where(employee_id: params[:employee_id]) if params[:employee_id].present?
          loans = loans.where(status: params[:status]) if params[:status].present?

          loans = loans.order("employees.last_name ASC, employees.first_name ASC, employee_loans.name ASC")

          schedules = loan_schedule_options
          @carried_amounts = carried_amounts(loans)
          render json: {
            loans: loans.map { |l| loan_payload(l) },
            loan_schedules: schedules,
            setup_gaps: schedules.reject { |schedule| schedule[:tracked] },
            loan_schedules_enabled: loan_schedules_enabled?,
            can_manage_loan_schedule_exceptions: can_manage_loan_schedule_exceptions?
          }
        end

        # GET /api/v1/admin/employee_loans/:id
        def show
          render json: { loan: loan_payload(@loan, include_transactions: true) }
        end

        # POST /api/v1/admin/employee_loans
        def create
          raw_attributes = loan_params.to_h.symbolize_keys
          setup_mode = raw_attributes.delete(:balance_setup_mode).presence || "new_loan"
          schedule_kind = raw_attributes.delete(:schedule_kind)
          schedule_id = raw_attributes.delete(:schedule_id)
          schedule_fingerprint = raw_attributes.delete(:schedule_fingerprint)
          attributes = scoped_loan_attributes(raw_attributes)
          return if performed?

          employee = Employee.find_by(id: attributes[:employee_id], company_id: current_company_id)
          unless employee
            return render json: { error: "Employee not found" }, status: :not_found
          end

          loan = LoanSchedules::LoanSettings.with_write_locks(company: current_company, attributes: attributes) do
            EmployeeLoanSetupService.new(company: current_company, actor: current_user).create!(
              employee: employee, attributes: attributes, setup_mode: setup_mode,
              schedule_kind: schedule_kind, schedule_id: schedule_id, schedule_fingerprint: schedule_fingerprint
            )
          end

          render json: { loan: loan_payload(loan) }, status: :created
        rescue ActiveRecord::RecordNotUnique
          render json: { error: "This loan schedule was linked by another update; reload Loans and try again" }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ModuleSwitch::Off => e
          render json: { error: e.message, code: "loan_schedules_off" }, status: :unprocessable_entity
        end

        # PATCH /api/v1/admin/employee_loans/:id
        def update
          attributes = scoped_loan_attributes(loan_update_params)
          return if performed?

          LoanSchedules::LoanSettings.with_write_locks(company: current_company, attributes: attributes, loan: @loan) do
            @loan.with_lock do
              if attributes.key?(:deduction_type_id) && attributes[:deduction_type_id].to_s != @loan.deduction_type_id.to_s
                return render json: { error: "A loan repayment schedule cannot be reassigned; suspend it and create a separate verified loan" }, status: :unprocessable_entity
              end
              schedule_before = @loan.deduction_schedule
              if @loan.update(attributes)
                sync_repayment_amount!(@loan)
                record_schedule_change!(@loan, schedule_before)
                render json: { loan: loan_payload(@loan) }
              else
                render json: { errors: @loan.errors.full_messages }, status: :unprocessable_entity
              end
            end
          end
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        rescue ModuleSwitch::Off => e
          render json: { error: e.message, code: "loan_schedules_off" }, status: :unprocessable_entity
        end

        # DELETE /api/v1/admin/employee_loans/:id
        def destroy
          @loan.with_lock do
            if @loan.loan_transactions.payments.any? || PayrollItemDeduction.exists?(employee_loan_id: @loan.id) ||
                @loan.schedule_entries.exists? || @loan.loan_schedule_lines.exists?
              return render json: { error: "Cannot delete a loan used by payroll or with payment history; suspend it instead" }, status: :unprocessable_entity
            end

            @loan.employee_payroll_fields.each { |schedule| schedule.update!(active: false) }
            @loan.employee.employee_deductions.where(deduction_type_id: @loan.deduction_type_id).update_all(active: false) if @loan.deduction_type_id
            @loan.destroy!
          end
          render json: { message: "Loan deleted" }
        end

        # POST /api/v1/admin/employee_loans/:id/record_payment
        def record_payment
          amount = BigDecimal(params[:amount].to_s)
          actual = @loan.record_payment!(
            amount: amount,
            date: params[:date].present? ? Date.parse(params[:date]) : nil,
            notes: params[:notes],
            recorded_by: current_user,
            # "Apply to carried amount" (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §6.4); omitted, it applies
            # when scheduled loan deductions are on.
            apply_to_carried: params.key?(:apply_to_carried_amount) ? ActiveModel::Type::Boolean.new.cast(params[:apply_to_carried_amount]) : nil
          )
          render json: { loan: loan_payload(@loan.reload, include_transactions: true), amount_applied: actual }
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ModuleSwitch::Off => e
          render json: { error: e.message, code: "loan_schedules_off" }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/employee_loans/:id/record_addition
        def record_addition
          amount = BigDecimal(params[:amount].to_s)
          @loan.record_addition!(
            amount: amount,
            date: params[:date].present? ? Date.parse(params[:date]) : nil,
            notes: params[:notes],
            recorded_by: current_user
          )
          render json: { loan: loan_payload(@loan.reload, include_transactions: true) }
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/employee_loans/:id/mark_paid_off
        def mark_paid_off
          @loan.mark_paid_off!(
            date: params[:date].present? ? Date.parse(params[:date]) : nil,
            notes: params[:notes],
            recorded_by: current_user
          )
          render json: { loan: loan_payload(@loan.reload, include_transactions: true) }
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/employee_loans/:id/undo_paid_off
        def undo_paid_off
          skip_default_audit_log!
          input = params.permit(:status, :reason, :expected_version)
          @loan.undo_paid_off!(status: input[:status], reason: input[:reason], actor: current_user, expected_version: input[:expected_version])
          render json: restarted_loan_payload
        rescue EmployeeLoan::NoLongerPaidOff => e
          render json: { error: e.message, code: "loan_no_longer_paid_off" }, status: :unprocessable_entity
        rescue ArgumentError, LoanSchedules::Ledger::InvariantViolation => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/employee_loans/:id/suspend
        def suspend
          @loan.suspend!(notes: params[:notes])
          render json: { loan: loan_payload(@loan.reload, include_transactions: true) }
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/employee_loans/:id/reactivate
        def reactivate
          @loan.reactivate!(notes: params[:notes])
          render json: restarted_loan_payload
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/employee_loans/:id/loan_schedule
        # The loan detail's "Scheduled deductions" panel (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §6.3).
        def loan_schedule
          skip_default_audit_log!
          render json: { loan_schedule: loan_schedule_detail_payload(@loan) }
        end

        # POST /api/v1/admin/employee_loans/:id/waive_scheduled_carry { amount: (optional, default all), reason: }
        def waive_scheduled_carry
          skip_default_audit_log!
          entry = LoanSchedules::Waiver.call(loan: @loan, actor: current_user, reason: params[:reason], amount: params[:amount])
          render json: { waiver: { id: entry.id, amount: format("%.2f", entry.amount), reason: entry.reason },
            loan: loan_payload(@loan.reload, include_transactions: true), loan_schedule: loan_schedule_detail_payload(@loan) }
        rescue LoanSchedules::Waiver::Invalid, LoanSchedules::Ledger::InvariantViolation => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ModuleSwitch::Off => e
          render json: { error: e.message, code: "loan_schedules_off" }, status: :unprocessable_entity
        end

        # POST /api/v1/admin/employee_loans/:id/stop
        def stop
          ApplicationRecord.transaction do
            @loan.stop!(actor: current_user, reason: params[:reason])
            stop_repayment_schedule!(@loan)
          end
          render json: { loan: loan_payload(@loan.reload, include_transactions: true) }
        rescue ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        def restarted_loan_payload
          @loan.reload
          {
            loan: loan_payload(@loan, include_transactions: true),
            affected_payrolls: affected_payrolls
          }
        end

        # The loan is already saved. If this lookup fails, say the payrolls
        # couldn't be checked (nil), never that the undo or resume failed.
        def affected_payrolls
          LoanPayrollRecalculation.new(@loan).affected_payrolls
        rescue StandardError => e
          Rails.error.report(e, handled: true, severity: :error, context: { event: "loan_payroll_check_failed", employee_loan_id: @loan.id })
          nil
        end

        def set_loan
          @loan = EmployeeLoan.find_by(id: params[:id], company_id: current_company_id)
          return if @loan

          render json: { error: "Loan not found" }, status: :not_found
        end

        def loan_params
          params.require(:employee_loan).permit(
            :employee_id, :name, :original_amount, :payment_amount,
            :start_date, :first_deduction_date, :deduction_type_id, :notes,
            :opening_balance, :balance_as_of, :balance_source,
            :principal_amount_known, :tracking_mode, :balance_setup_mode, :schedule_kind, :schedule_id, :schedule_fingerprint,
            :deduction_schedule
          )
        end

        def loan_update_params
          params.require(:employee_loan).permit(
            :name, :payment_amount, :first_deduction_date, :notes, :deduction_type_id, :deduction_schedule
          )
        end

        # docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §6.2: a schedule change is
        # audited with the setting before and after.
        def record_schedule_change!(loan, before)
          return if loan.deduction_schedule == before

          AuditLog.record!(user: current_user, company_id: loan.company_id, action: "employee_loans#update",
            record_type: "EmployeeLoan", record_id: loan.id, subject_name: loan.name,
            metadata: { changed_fields: loan.saved_changes.keys - %w[updated_at],
              before_values: loan.saved_changes.except("updated_at").transform_values(&:first),
              after_values: loan.saved_changes.except("updated_at").transform_values(&:last),
              deduction_schedule: { before: before, after: loan.deduction_schedule } })
        end

        # One grouped query for the list: carried amounts of loans with schedule entries.
        def carried_amounts(loans)
          signs = LoanSchedules::Ledger::SIGNS
          EmployeeLoanScheduleEntry.where(employee_loan_id: loans.map(&:id)).group(:employee_loan_id, :entry_type).sum(:amount)
            .each_with_object(Hash.new(0.to_d)) { |((loan_id, type), amount), totals| totals[loan_id] += signs.fetch(type) * amount.to_d }
        end

        def loan_schedules_enabled?
          current_company.present? && ModuleSwitch.on?(current_company, LoanSchedules::SCHEDULE_KEY)
        end

        def can_manage_loan_schedule_exceptions?
          StaffRolePolicy.allowed?(current_user, :manage_loan_schedule_exceptions, company: current_company)
        end

        def loan_schedule_detail_payload(loan)
          LoanSchedules::LoanSettings.detail(loan).merge(can_manage: can_manage_loan_schedule_exceptions?)
        end

        def scoped_loan_attributes(raw_params)
          attributes = raw_params.to_h.symbolize_keys
          return attributes unless attributes[:deduction_type_id].present?

          deduction_type = DeductionType.find_by(
            id: attributes[:deduction_type_id],
            company_id: current_company_id
          )
          unless deduction_type
            render json: { error: "Deduction type not found" }, status: :not_found
            return {}
          end

          attributes[:deduction_type_id] = deduction_type.id
          attributes
        end

        def sync_repayment_amount!(loan)
          return unless loan.payment_amount

          loan.employee_payroll_fields.each { |schedule| schedule.update!(amount: loan.payment_amount) }
          if loan.deduction_type_id
            loan.employee.employee_deductions.where(deduction_type_id: loan.deduction_type_id).each do |schedule|
              schedule.update!(amount: loan.payment_amount, is_percentage: false)
            end
          end
        end

        def stop_repayment_schedule!(loan)
          loan.employee_payroll_fields.each { |schedule| schedule.update!(active: false) }
          return unless loan.deduction_type_id

          loan.employee.employee_deductions.where(deduction_type_id: loan.deduction_type_id).update_all(active: false, updated_at: Time.current)
        end

        def loan_schedule_options
          tracked_loans = EmployeeLoan.where(company_id: current_company_id).to_a
          tracked_deductions = tracked_loans.filter_map do |loan|
            [ loan.employee_id, loan.deduction_type_id ] if loan.deduction_type_id.present?
          end.to_set

          deduction_schedules = EmployeeDeduction.active
            .joins(:employee, :deduction_type)
            .where(employees: { company_id: current_company_id })
            .where(deduction_types: { company_id: current_company_id, sub_category: "loan", active: true })
            .includes(:employee, :deduction_type)
            .map do |deduction|
              {
                kind: "employee_deduction",
                id: deduction.id,
                employee_id: deduction.employee_id,
                employee_name: deduction.employee.full_name,
                label: deduction.deduction_type.name,
                amount: deduction.amount,
                percentage: deduction.is_percentage? ? deduction.amount : nil,
                amount_type: deduction.is_percentage? ? "percentage" : "fixed",
                deduction_type_id: deduction.deduction_type_id,
                tracked: tracked_deductions.include?([ deduction.employee_id, deduction.deduction_type_id ])
              }
            end

          field_schedules = EmployeePayrollField.active
            .joins(:employee, :payroll_field_definition)
            .where(employees: { company_id: current_company_id })
            .where(payroll_field_definitions: { company_id: current_company_id, kind: "deduction", category: "loan", active: true })
            .includes(:employee, :employee_loan, :payroll_field_definition)
            .map do |assignment|
              {
                kind: "payroll_field",
                id: assignment.id,
                employee_id: assignment.employee_id,
                employee_name: assignment.employee.full_name,
                label: assignment.payroll_field_definition.name,
                amount: assignment.amount || assignment.payroll_field_definition.default_amount,
                percentage: assignment.percentage || assignment.payroll_field_definition.default_percentage,
                amount_type: assignment.payroll_field_definition.amount_type,
                tracked: assignment.employee_loan.present?
              }
            end

          adjustment_schedules = Employee.where(company_id: current_company_id).flat_map do |employee|
            Employee.normalize_payroll_adjustments(employee.default_payroll_adjustments).each_with_index.filter_map do |adjustment, index|
              next unless EmployeeLoanSetupService.recurring_loan_adjustment?(adjustment)

              { kind: "recurring_adjustment", id: index + 1, employee_id: employee.id,
                employee_name: employee.full_name, label: adjustment["label"], amount: adjustment["amount"],
                amount_type: "fixed", tracked: false, source_fingerprint: EmployeeLoanSetupService.adjustment_fingerprint(adjustment) }
            end
          end

          (deduction_schedules + field_schedules + adjustment_schedules).sort_by do |schedule|
            [ schedule[:employee_name].to_s, schedule[:label].to_s ]
          end
        end

        def loan_payload(loan, include_transactions: false)
          field_schedule = loan.employee_payroll_fields.includes(:payroll_field_definition).first
          legacy_schedule = loan.employee.employee_deductions.find_by(deduction_type_id: loan.deduction_type_id) if loan.deduction_type_id
          schedule = field_schedule || legacy_schedule
          schedule_active = schedule&.active? && loan.active?
          schedule_active &&= field_schedule.payroll_field_definition.active? && (field_schedule.end_date.blank? || field_schedule.end_date >= PayrollBusinessClock.today) if field_schedule
          schedule_active &&= loan.deduction_type.active? if legacy_schedule
          payload = {
            id: loan.id,
            employee_id: loan.employee_id,
            employee_name: loan.employee.full_name,
            name: loan.name,
            tracking_mode: loan.tracking_mode,
            original_amount: loan.original_amount,
            opening_balance: loan.opening_balance,
            current_balance: loan.current_balance,
            balance_as_of: loan.balance_as_of,
            balance_source: loan.balance_source,
            principal_amount_known: loan.principal_amount_known,
            created_by_name: loan.created_by&.name,
            payment_amount: loan.payment_amount,
            start_date: loan.start_date,
            first_deduction_date: loan.first_deduction_date,
            scheduled: schedule.present?,
            schedule_active: !!schedule_active,
            effective_first_deduction_date: [ loan.first_deduction_date, loan.balance_as_of, field_schedule&.start_date ].compact.max,
            last_deduction_date: field_schedule&.end_date,
            paid_off_date: loan.paid_off_date,
            stopped_at: loan.stopped_at,
            stopped_by_name: loan.stopped_by&.name,
            status: loan.status,
            deduction_type_id: loan.deduction_type_id,
            deduction_schedule: loan.deduction_schedule,
            carried_amount: format("%.2f", @carried_amounts ? @carried_amounts[loan.id] : carried_amounts([ loan ])[loan.id]),
            notes: loan.notes,
            created_at: loan.created_at,
            updated_at: loan.updated_at
          }

          if include_transactions
            payload[:payoff_undo] = loan.payoff_undo_preview if loan.paid_off?
            payload[:transactions] = loan.loan_transactions.chronological.map do |txn|
              {
                id: txn.id,
                transaction_type: txn.transaction_type,
                amount: txn.amount,
                balance_before: txn.balance_before,
                balance_after: txn.balance_after,
                transaction_date: txn.transaction_date,
                notes: txn.notes,
                source: txn.source,
                recorded_by_name: txn.recorded_by&.name,
                pay_period_id: txn.pay_period_id,
                reverses_transaction_id: txn.reverses_transaction_id,
                created_at: txn.created_at
              }
            end
          end

          payload
        end
      end
    end
  end
end
