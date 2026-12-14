# frozen_string_literal: true

module Api
  module V1
    module Admin
      module CertifiedPayroll
        # Certified hours entry (docs/certified-payroll/BUILD_PLAN.md CP-1.1): the
        # weekly grid saves one employee's lines on one pay period, and the CSV
        # import previews a file and then saves it all or none. Both replace the
        # named employees' entries on the pay period.
        class TimeEntriesController < BaseController
          # Recovery reads with the switch off too (CALCULATION_DESIGN.md §5.6).
          skip_before_action :require_module_on!, only: :recovery

          rescue_from ::CertifiedPayroll::TimeEntries::Rejected do |error|
            render json: { error: error.message }.merge(::CertifiedPayroll::HoursPresenter.batch_problems(error.batch)),
              status: :unprocessable_entity
          end
          rescue_from ::CertifiedPayroll::HoursImport::Invalid do |error|
            render json: { error: error.message }, status: :unprocessable_entity
          end

          def index
            ModuleSwitch.with_open_family!(current_company, parent_key: ::CertifiedPayroll::Setup::KEY, required_keys: [ ::CertifiedPayroll::Setup::KEY ]) do
              period = params[:pay_period_id].present? ? find_pay_period : ::CertifiedPayroll::HoursPresenter.default_pay_period(current_company)
              render json: screen(period)
            end
          end

          # pay_period_id, employee_id, entries: [{ work_date, sequence_in_day, start_time, project_id, classification_id, hours_worked }].
          # An empty list clears the employee's entries on the pay period.
          def replace
            period = find_pay_period
            employee = Employee.where(company_id: current_company.id).w2_employees.find(params[:employee_id])
            raise ::CertifiedPayroll::Setup::Invalid, "Send the employee's lines as a list." unless params.key?(:entries)

            raw = params[:entries].nil? ? [] : params[:entries]
            ::CertifiedPayroll::TimeEntries.replace!(pay_period: period, employee_ids: [ employee.id ], actor: current_user,
              source_type: "manual_entry", revalidate: revalidate) do
              ::CertifiedPayroll::TimeEntries.grid_lines(employee.id, raw)
            end
            render json: screen(period.reload)
          end

          # pay_period_id, text: pasted CSV or tab-separated hours. Without commit it only previews; with
          # commit: true it saves every line, or none when any line has an error.
          def import
            period = find_pay_period
            text = params[:text].to_s
            unless ActiveModel::Type::Boolean.new.cast(params[:commit])
              import = ::CertifiedPayroll::HoursImport.new(pay_period: period, text: text)
              return render json: { import: ::CertifiedPayroll::HoursPresenter.hours_import(import, import.batch), committed: false }
            end

            import = nil
            begin
              _entries, batch = ::CertifiedPayroll::TimeEntries.replace!(pay_period: period, employee_ids: [], actor: current_user,
                source_type: "csv_import", revalidate: revalidate) do |locked_period|
                import = ::CertifiedPayroll::HoursImport.new(pay_period: locked_period, text: text)
                import.lines
              end
            rescue ::CertifiedPayroll::TimeEntries::Rejected => error
              return render json: { error: "Some lines could not be imported. Nothing was changed.",
                                    import: ::CertifiedPayroll::HoursPresenter.hours_import(import, error.batch) },
                status: :unprocessable_entity
            end
            render json: { import: ::CertifiedPayroll::HoursPresenter.hours_import(import, batch), committed: true }.merge(screen(period.reload))
          end

          # GET recovery: certified hours still on open (draft or calculated)
          # payrolls, one row per worker and payroll, with the paycheck's state,
          # so staff can remove them or reset certified pay with the switch on
          # or off (docs/certified-payroll/CALCULATION_DESIGN.md §1.4 steps 3 and
          # 8, §5.6). Read only.
          def recovery
            render json: { rows: ::CertifiedPayroll::Recovery.rows(current_company), can_manage: can_manage? }
          end

          private

          def find_pay_period
            PayPeriod.where(company_id: current_company.id).find(params[:pay_period_id])
          end

          def can_manage?
            StaffRolePolicy.allowed?(current_user, :payroll_operations, company: current_company)
          end

          def screen(period)
            ::CertifiedPayroll::HoursPresenter.screen(company: current_company, pay_period: period, can_manage: can_manage?)
          end
        end
      end
    end
  end
end
