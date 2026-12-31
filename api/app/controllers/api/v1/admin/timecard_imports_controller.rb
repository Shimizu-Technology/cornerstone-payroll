# frozen_string_literal: true

require "csv"

module Api
  module V1
    module Admin
      class TimecardImportsController < BaseController
        include TrigramMatching

        MAX_CSV_BYTES = 10.megabytes

        before_action :set_pay_period
        around_action :with_financial_pay_period_lock, only: :apply

        # POST /api/v1/admin/pay_periods/:pay_period_id/preview_timecard_import
        # Accepts CSV (file upload or raw text) from the Timecard OCR app export.
        # Returns parsed rows with fuzzy-matched employee mappings for review.
        def preview
          file = params[:file].presence
          text = params[:csv_text].presence
          return render json: { error: "No CSV data provided" }, status: :unprocessable_entity unless file || text
          unless file ? file.is_a?(ActionDispatch::Http::UploadedFile) : text.is_a?(String)
            return render json: { error: "Upload a CSV file or paste CSV text." }, status: :unprocessable_entity
          end
          if (file ? file.size : text.bytesize) > MAX_CSV_BYTES
            return render json: { error: "Timecard CSVs must be 10 MiB or smaller. Split the CSV and try again." }, status: 413
          end

          csv_data = file ? file.read : text
          rows = parse_csv(csv_data)
          return render json: { error: "CSV is empty or has no data rows" }, status: :unprocessable_entity if rows.empty?

          employees = Employee.active.where(company_id: current_company_id).to_a
          mapped = rows.map { |row| match_row_to_employee(row, employees) }

          render json: {
            preview: mapped,
            all_employees: employees.map { |e| { id: e.id, name: e.full_name } },
            total_rows: mapped.size,
            matched: mapped.count { |m| m[:employee_id].present? },
            unmatched: mapped.count { |m| m[:employee_id].nil? }
          }
        end

        # POST /api/v1/admin/pay_periods/:pay_period_id/apply_timecard_import
        # Applies confirmed timecard mappings to the pay period's payroll items.
        # Body: { mappings: [{ employee_id: 123, regular_hours: 80, overtime_hours: 4 }, ...] }
        def apply
          unless @pay_period.can_edit?
            return render json: { error: "Cannot apply to a non-draft pay period" }, status: :unprocessable_entity
          end

          mappings = Array(params[:mappings])
          return render json: { error: "No mappings provided" }, status: :unprocessable_entity if mappings.empty?

          PayrollSubmissions::Raises.refuse_import_while_waiting!(@pay_period)
          results = { applied: [], skipped: [], errors: [] }
          excluded_employee_ids = @pay_period.pay_period_excluded_employees.pluck(:employee_id).to_set
          worksheet_expectation = PayPeriodWorksheetDrafts.expectation(params)
          @worksheet_drafts.check_change!(touched: timecard_worksheet_touched(mappings, excluded_employee_ids),
            expectation: worksheet_expectation)

          ActiveRecord::Base.transaction do
            hours_before = {}
            applied_items = {}
            mappings.each do |mapping|
              eid = mapping[:employee_id].to_i
              next if eid.zero?

              employee = Employee.active.find_by(id: eid, company_id: current_company_id)
              unless employee
                results[:errors] << { employee_id: eid, error: "Employee not found or inactive" }
                next
              end
              if excluded_employee_ids.include?(employee.id)
                results[:skipped] << { employee_id: employee.id, name: employee.full_name, reason: "Excluded from this pay period" }
                next
              end

              existing_item = @pay_period.payroll_items.find_by(employee_id: employee.id)
              if (readiness_blocker = PayrollReadinessPolicy.readiness_blocker_for(pay_period: @pay_period, employee: employee, payroll_item: existing_item))
                results[:skipped] << {
                  employee_id: employee.id,
                  employee_name: employee.full_name,
                  name: employee.full_name,
                  reason: "Skipped — #{readiness_blocker.reason} Hours were not imported.",
                  code: "employee_readiness_incomplete",
                  missing_keys: readiness_blocker.missing_keys
                }
                next
              end

              item = @pay_period.payroll_items.find_or_initialize_by(employee_id: employee.id)
              if item.new_record?
                item.company_id = current_company_id
                item.employment_type = employee.payroll_compensation_on(@pay_period.end_date).employment_type
                item.pay_rate = employee.default_payroll_rate_on(@pay_period.end_date)
              end

              saved_hours = PayrollHoursLimit.hours_of(item)
              hours_before[eid] ||= saved_hours
              typed = { regular: mapping[:regular_hours], overtime: mapping[:overtime_hours] }
              if (message = PayrollHoursLimit.not_a_number_message(typed))
                raise ArgumentError, "#{employee.full_name}: #{message}"
              end
              entered = saved_hours.merge(
                { "hours_worked" => typed[:regular], "overtime_hours" => typed[:overtime] }.compact_blank
              )
              if (message = PayrollHoursLimit.message(entered, saved_hours, @pay_period.start_date, @pay_period.end_date))
                raise ArgumentError, "#{employee.full_name}: #{message}"
              end

              # Paid time off comes off first and goes back on last, whoever owns it.
              held_leave = PayrollIntake::ClientPaidLeave.hold!(item)
              unless hours_source_write.accept?(item, source: "timecard_ocr")
                PayrollIntake::ClientPaidLeave.keep_for_staff!(item)
                results[:skipped] << { employee_id: employee.id, name: employee.full_name, reason: HoursSources::Write::KEPT_SAVED_HOURS }
                next
              end

              item.hours_worked = mapping[:regular_hours].to_f if mapping[:regular_hours].present?
              item.overtime_hours = mapping[:overtime_hours].to_f if mapping[:overtime_hours].present?
              PayrollIntake::ClientPaidLeave.put_back!(item, held_leave) if held_leave
              item.import_source = "timecard_ocr"
              item.import_origin = "timecard_ocr"
              item.save!
              applied_items[eid] = item

              results[:applied] << {
                employee_id: employee.id,
                employee_name: employee.full_name,
                hours_worked: item.hours_worked,
                overtime_hours: item.overtime_hours
              }
            end

            # Several CSV rows can map to one employee. Confirm the final
            # hours from the batch against the paycheck before the batch.
            applied_items.each do |employee_id, item|
              PayrollHoursLimit.require_confirmation!(PayrollHoursLimit.hours_of(item), hours_before.fetch(employee_id),
                period: @pay_period, employee: item.employee, confirmation: high_hours_confirmation(employee_id))
            end
          end
          if results[:applied].any?
            applied = results[:applied].to_h { |row| [ row[:employee_id], PayPeriodWorksheetDrafts::HOURS_FIELDS ] }
            @worksheet_drafts.preserve_through_change!(touched: applied, expectation: worksheet_expectation)
          elsif !@worksheet_drafts.firm_ops_on?
            @worksheet_drafts.preserve_through_change!(touched: {}, expectation: worksheet_expectation)
          end

          render json: results
        rescue ActiveRecord::RecordInvalid, ArgumentError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        private

        # Employees whose rows this import will write, so an overlap prompt never
        # names someone the import skips (missing, excluded, not ready, or kept).
        def timecard_worksheet_touched(mappings, excluded_employee_ids)
          ids = mappings.filter_map { |mapping| mapping[:employee_id].to_i.nonzero? }.uniq - excluded_employee_ids.to_a
          items = @pay_period.payroll_items.where(employee_id: ids).index_by(&:employee_id)
          Employee.active.where(id: ids, company_id: current_company_id).each_with_object({}) do |employee, touched|
            item = items[employee.id]
            next if PayrollReadinessPolicy.readiness_blocker_for(pay_period: @pay_period, employee: employee, payroll_item: item)
            next if hours_source_write.will_keep?(item, source: "timecard_ocr")

            touched[employee.id] = PayPeriodWorksheetDrafts::HOURS_FIELDS
          end
        end

        def with_financial_pay_period_lock
          PayPeriodWorksheetDrafts.with_lock(@pay_period, actor: current_user, requires_new: true) do |drafts|
            @worksheet_drafts = drafts
            yield
            raise ActiveRecord::Rollback if response.status >= 400
          end
        end

        def set_pay_period
          @pay_period = PayPeriod.find(params[:pay_period_id])
          unless @pay_period.company_id == current_company_id
            render json: { error: "Pay period not found" }, status: :not_found
          end
        end

        def parse_csv(raw)
          rows = []
          CSV.parse(raw, headers: true, liberal_parsing: true) do |csv_row|
            name = csv_row["Employee Name"].to_s.strip
            next if name.blank?

            rows << {
              employee_name: name,
              regular_hours: csv_row["Regular Hours"].to_s.strip,
              overtime_hours: csv_row["OT Hours"].to_s.strip,
              total_hours: csv_row["Total Hours"].to_s.strip,
              flags: csv_row["Flags"].to_s.strip
            }
          end
          rows
        end

        def match_row_to_employee(row, employees)
          name = row[:employee_name]
          best_match = nil
          best_score = 0

          employees.each do |emp|
            score = trigram_similarity(name, emp.full_name)
            if score > best_score
              best_score = score
              best_match = emp
            end

            # Also try last_name, first_name format
            reversed = "#{emp.last_name}, #{emp.first_name}"
            rev_score = trigram_similarity(name, reversed)
            if rev_score > best_score
              best_score = rev_score
              best_match = emp
            end
          end

          threshold = 0.6
          matched = best_score >= threshold

          {
            csv_name: name,
            regular_hours: row[:regular_hours],
            overtime_hours: row[:overtime_hours],
            total_hours: row[:total_hours],
            flags: row[:flags],
            employee_id: matched ? best_match&.id : nil,
            employee_name: matched ? best_match&.full_name : nil,
            match_score: best_score.round(2)
          }
        end
      end
    end
  end
end
