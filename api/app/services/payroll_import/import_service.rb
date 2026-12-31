# frozen_string_literal: true

module PayrollImport
  # Orchestrates the payroll import process:
  # 1. Parse Revel PDF (hours only; source pay values are never imported)
  # 2. Parse Excel template (tips, loans, and explicit per-payroll bonuses)
  # 3. Match names to Employee records
  # 4. Return preview data
  # 5. Apply import to create/update PayrollItems
  class ImportService
    attr_reader :pay_period, :company_id, :actor

    # Inputs apply! replaces on a saved row. Manual bonuses, manual one-time
    # items and saved period pay without a workbook amount are kept.
    REPLACED_INPUTS = %i[hours_worked overtime_hours reported_tips tips tips_paid_out loan_deduction].freeze

    # A saved row needs the replace confirmation only when this import would
    # replace something staff entered by hand. A row that holds only an
    # owner's period pay is kept as it is, unless the workbook sends a
    # different amount for that owner.
    def self.overwrite_required?(item, source_period_pay: nil)
      return false if item.blank? || !item.persisted? || item.tracks_reviewed_hours?
      return true if REPLACED_INPUTS.any? { |field| item.public_send(field).to_d.nonzero? }
      job_hours = Array(item.wage_rate_hours).sum { |entry| entry.to_h.stringify_keys.values_at("regular_hours", "overtime_hours").sum(&:to_d) }
      return true if job_hours.nonzero?

      amount = BigDecimal(source_period_pay.to_s, exception: false)
      manual = LivePreviewRowState.manual_period_pay(item)
      amount.present? && amount.positive? && manual.present? && manual != amount
    end

    def initialize(pay_period, actor: nil, hours_write: nil, source: "mosa_revel")
      @pay_period = pay_period
      @company_id = pay_period.company_id
      @actor = actor
      @hours_write = hours_write || HoursSources::Write.new(actor: actor)
      @hours_source = source
    end

    # Preview: parse files and match names without persisting
    # @param pdf_file [File, nil] Revel POS PDF
    # @param excel_file [File, nil] Tips/Loans Excel
    # @param pdf_records [Array<Hash>, nil] pre-parsed PDF rows (optional)
    # @param excel_records [Array<Hash>, nil] pre-parsed Excel rows (optional)
    # @return [Hash] preview data with matched employees
    def preview(pdf_file: nil, excel_file: nil, pdf_records: nil, excel_records: nil)
      employees = Employee.active.where(company_id: company_id).with_compensation_history
      employees_by_id = employees.index_by(&:id)
      matcher = NameMatcher.new(employees)

      pdf_records ||= (pdf_file ? RevelPdfParser.parse_file(pdf_file) : [])
      excel_records ||= (excel_file ? LoanTipExcelParser.parse_file(excel_file) : [])

      # Pre-match all Excel records to employee IDs using the fuzzy NameMatcher
      # so tips/loans are correctly linked even when names have middle initials or typos.
      excel_lookup = build_excel_lookup(excel_records, matcher, employees_by_id)
      excel_by_employee_id = excel_lookup.fetch(:by_employee_id)

      matched = []
      unmatched_pdf_names = []
      low_confidence_matches = excel_lookup.fetch(:low_confidence_matches)

      pdf_records.each do |pdf_row|
        match = matcher.match_pdf_name(pdf_row[:employee_name])

        if match
          employee = employees_by_id[match[:employee_id]]
          next unless employee

          excel_data = excel_by_employee_id[employee.id]
          matched << build_preview_row(pdf_row, employee, match, excel_data)
          if low_confidence?(match)
            low_confidence_matches << build_match_review("Revel hours", pdf_row[:employee_name], employee, match)
          end
        else
          unmatched_pdf_names << pdf_row[:employee_name]
        end
      end

      # Handle Excel-only employees (have tips/loans but no PDF hours)
      excel_by_employee_id.each do |emp_id, excel_data|
        next if matched.any? { |m| m[:employee_id] == emp_id }

        employee = employees_by_id[emp_id]
        next unless employee

        excel_match = { employee_id: emp_id, confidence: 1.0, matched_name: employee.full_name }
        matched << build_preview_row(nil, employee, excel_match, excel_data)
      end

      # Variable base salary needs a separate reviewed amount even when the
      # owner is absent from both source files. Never infer it from annual pay
      # or another owner's instructions. Keep setup provenance explicit.
      if pay_period.includes_base_salary?
        excluded_ids = pay_period.pay_period_excluded_employees.pluck(:employee_id).to_set
        # Only owners on this period's roster: hire, termination and intake rules apply.
        eligible_ids = Employee.where(company_id: company_id)
          .eligible_for_period(pay_period.start_date, pay_period.end_date).pluck(:id).to_set
        employees_by_id.each_value do |employee|
          next unless employee.payroll_compensation_on(pay_period.end_date).variable_salary?
          next if excluded_ids.include?(employee.id)
          next unless eligible_ids.include?(employee.id)
          next if matched.any? { |row| row[:employee_id] == employee.id }

          match = { employee_id: employee.id, confidence: 1.0, matched_name: employee.full_name }
          matched << build_preview_row(nil, employee, match, nil).merge(payroll_setup_only: true)
        end
      end

      duplicate_employee_matches = matched
        .group_by { |row| row[:employee_id] }
        .filter_map do |employee_id, rows|
          next unless rows.many?

          {
            employee_id: employee_id,
            employee_name: rows.first[:employee_name],
            source_names: rows.filter_map { |row| row[:pdf_employee_name] }.uniq
          }
        end

      unmatched_excel_names = excel_lookup.fetch(:unmatched_names)

      {
        matched: matched,
        unmatched_pdf_names: unmatched_pdf_names,
        unmatched_excel_names: unmatched_excel_names,
        duplicate_employee_matches: duplicate_employee_matches,
        low_confidence_matches: low_confidence_matches.uniq,
        pdf_count: pdf_records.length,
        excel_count: excel_records.length,
        matched_count: matched.length,
        can_apply: unmatched_pdf_names.empty? && unmatched_excel_names.empty? && duplicate_employee_matches.empty? &&
          matched.none? { |row| Array(row[:loan_reconciliation_errors]).any? }
      }
    end

    # A submitted employee may be absent from both files. Keep the same setup,
    # loan reconciliation and payroll inputs as the ordinary import builder.
    def client_change_preview(employee)
      raise ArgumentError, "Employee must belong to this client" unless employee.company_id == company_id

      build_preview_row(nil, employee, { employee_id: employee.id, confidence: 1.0, matched_name: employee.full_name }, nil)
        .merge(payroll_setup_only: true)
    end

    # Apply: persist matched import data to PayrollItems
    # @param matched [Array<Hash>] preview rows to apply
    # @param force_overwrite [Boolean] allow overwriting non-import existing payroll items
    # @param tips_paid_out_from_tips [Boolean] when true, imported tips were already paid daily and should offset the check
    # @param overwrite_employee_ids [Array<Integer>, nil] when given, force_overwrite covers only these employees
    # @return [Hash] results with success/error counts
    def apply!(matched:, force_overwrite: false, tips_paid_out_from_tips: false, overwrite_employee_ids: nil)
      Company.find(company_id).with_lock do
        pay_period.with_lock do
          apply_locked!(
            matched: matched,
            force_overwrite: force_overwrite,
            tips_paid_out_from_tips: tips_paid_out_from_tips,
            overwrite_employee_ids: overwrite_employee_ids
          )
        end
      end
    end

    # Rebuilds an added-back worker's row from this import's applied row,
    # without hours; staff enter hours next. The caller holds the locks and
    # leaves out anything that is no longer safe to restore.
    def restore_without_hours!(employee:, row:, tips_paid_out_from_tips:, evidence: {})
      raise ArgumentError, "Employee must belong to this client" unless employee.company_id == company_id

      if (readiness_blocker = PayrollReadinessPolicy.readiness_blocker_for(pay_period: pay_period, employee: employee))
        raise ArgumentError, "Skipped — #{readiness_blocker.reason} Hours were not imported."
      end

      payroll_item = pay_period.payroll_items.find_or_initialize_by(employee_id: employee.id)
      raise ArgumentError, "#{employee.full_name} already has a payroll row in this run." if payroll_item.persisted?

      PayrollItem.transaction(requires_new: true) do
        # The paycheck is about to be built: recalculation rewrites scheduled
        # loan lines, which an approved run freezes. A refused restore keeps
        # the approval.
        PayrollFrozenLines.release!(pay_period, reason: "A worker was added back from a payroll import after approval.")

        payroll_item.company_id = pay_period.company_id
        apply_employment!(payroll_item, employee)
        deductions = row[:loan_deduction].to_d.positive? || Array(row[:loan_reconciliation_matches]).any? ||
          Array(row[:payroll_components]).any? { |component| component.to_h.with_indifferent_access[:kind] == "deduction" }
        zero_hours = { "regular_hours" => "0.0", "overtime_hours" => "0.0" }
        payroll_item.custom_columns_data = payroll_item.custom_columns_data.to_h.merge(
          "missing_source_hours" => deductions,
          "mosa_missing_revel_hours" => deductions,
          # No hours came back, so a later Revel import asks before replacing
          # the hours staff enter now.
          "imported_hours" => zero_hours,
          "mosa_imported_hours" => zero_hours,
          "import_add_back" => evidence.deep_stringify_keys
        )
        apply_source_amounts!(payroll_item, employee, row, tips_paid_out_from_tips: tips_paid_out_from_tips)
        payroll_item.calculate!
      end
      payroll_item
    end

    # Whether Employee Loans or other loan setup deducts on its own this payday.
    def loan_setup_due?(employee)
      configured_loan_due?(employee)
    end

    # Why apply would refuse this one-time item, or nil.
    def component_error(component)
      validate_component!(component)
      nil
    rescue ArgumentError => e
      e.message
    end

    private

    # Before a row that cleared its skip and error checks is built: its
    # recalculation rewrites scheduled loan lines, which an approved run
    # freezes. An apply that skips or refuses every row keeps the approval.
    def release_frozen_lines!
      PayrollFrozenLines.release!(pay_period, reason: "A payroll import was applied after approval.")
    end

    # Only for an employee with a scheduled loan, or one that had a schedule
    # (a loan moved back to every payday after preview), so every-payday
    # imports keep today's behavior (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §8).
    def scheduled_loan_change_since_review(employee, row)
      return unless employee.employee_loans.any? { |loan| LoanSchedules.applies?(loan) || loan.schedule_entries.exists? }

      LoanReconciliation.change_since_review(employee: employee, pay_period: pay_period, row: row)
    end

    def apply_employment!(payroll_item, employee)
      payroll_item.employment_type = employee.payroll_compensation_on(pay_period.end_date).employment_type
      payroll_item.payment_delivery_method ||= employee.payment_delivery_method.presence || "paper_check"
      payroll_item.pay_rate = employee.payroll_rate_on(pay_period.end_date)
      payroll_item.additional_withholding = employee.additional_withholding.to_f if payroll_item.new_record?
    end

    # Everything a source row writes besides hours and period pay.
    def apply_source_amounts!(payroll_item, employee, row, tips_paid_out_from_tips:, preserve_source: false)
      # Set tips from Excel — reported_tips is the taxable tip source of truth.
      # Legacy `tips` is cleared to prevent historical double counting.
      payroll_item.reported_tips = row[:total_tips].to_f
      row_tips_paid_out = if row[:tips_already_paid].nil?
        tips_paid_out_from_tips
      else
        row[:tips_already_paid]
      end
      payroll_item.tips_paid_out = row_tips_paid_out ? row[:total_tips].to_f : 0.0
      payroll_item.tips = 0.0  # Reset to avoid double-counting
      payroll_item.tip_pool = row[:tip_pool] if row[:tip_pool]
      payroll_item.loan_deduction = row[:loan_deduction].to_f if row[:loan_deduction]
      PayrollBonusInput.import!(payroll_item, row[:bonus])
      unless preserve_source
        payroll_item.import_source = "mosa_revel"
        payroll_item.import_origin = "intake"
      end
      payroll_item.sync_default_payroll_adjustments!(employee)
      apply_imported_components!(payroll_item, row[:payroll_components])
    end

    def saved_hours?(item)
      item.wage_rate_hours.any? { |job| PayrollWageRateInput::HOUR_ATTRIBUTES.any? { |field| job[field].to_d.nonzero? } } ||
        [ item.hours_worked, item.overtime_hours, item.holiday_hours, item.pto_hours ].any? { |hours| hours.to_d.nonzero? }
    end

    # Saved hours stay on their job unless staff picked another in the review.
    # Hours split over several jobs offer none to pick.
    def job_changed_in_review?(item, employee, row)
      return false unless row[:wage_rate_picked]

      saved_on = WageRateChoice.new(employee: employee, pay_period: pay_period).preview(paycheck: item)[:selected_wage_rate_id]
      saved_on.present? && saved_on.to_s != row[:selected_wage_rate_id].to_s
    end

    # Somebody moved to or from a salary or flat fee is paid the new way.
    def hourly_before_and_now?(item, employee)
      now = employee.payroll_compensation_on(pay_period.end_date)
      now.hourly_pay_basis? && PayrollCompensationImpact.saved_rate_unit(item, fallback: now) == PayrollCompensationImpact.compensation_rate_unit(now)
    end

    # After a raise, the same hours and jobs are paid at the new rates, as
    # Calculate does on the worksheet. Returns whether there was one.
    def reprice_after_raise!(item)
      return false unless PayrollCompensationImpact.recalculation_required?(item) && PayrollCompensationImpact.applies_to?(item)

      PayrollWageRateInput.prepare_for_recalculation!(item, pay_period)
      if item.wage_rate_hours.any?
        PayrollWageRateInput.reprice_saved!(item)
      else
        item.pay_rate = item.employee.default_payroll_rate_on(pay_period.end_date)
      end
      true
    end

    # What an earlier import wrote, or no hours at all when none did.
    def hours_imported_before(payroll_item)
      recorded = payroll_item.imported_hours_snapshot
      return recorded if recorded.is_a?(Hash)

      @applied_hours ||= LivePreviewRowState.applied_hours_by_employee(pay_period)
      @applied_hours[payroll_item.employee_id] || { "regular_hours" => "0.0", "overtime_hours" => "0.0" }
    end

    def apply_locked!(matched:, force_overwrite:, tips_paid_out_from_tips:, overwrite_employee_ids: nil)
      raise ArgumentError, "Cannot apply to a non-editable pay period" unless pay_period.can_edit?

      confirmed_ids = overwrite_employee_ids&.map(&:to_i)&.to_set

      results = { success: [], skipped: [], errors: [] }

      employee_ids = matched.map { |row| row[:employee_id] }.compact.uniq
      employees_by_id = Employee.where(id: employee_ids, company_id: company_id).with_compensation_history.index_by(&:id)
      rows_by_employee_id = matched.index_by { |row| row[:employee_id].to_i }
      excluded_employee_ids = pay_period.pay_period_excluded_employees.pluck(:employee_id).to_set
      existing_items_by_employee_id = pay_period.payroll_items.where(employee_id: employee_ids)
        .includes(:correction_for_payroll_item, :financial_correction_origin_item).index_by(&:employee_id)
      readiness_blockers_by_employee_id = employees_by_id.each_with_object({}) do |(eid, employee), map|
        next if excluded_employee_ids.include?(eid)

        blocker = PayrollReadinessPolicy.readiness_blocker_for(
          pay_period: pay_period,
          employee: employee,
          payroll_item: existing_items_by_employee_id[eid]
        )
        map[eid] = blocker if blocker
      end

      matched.each do |row|
        next if excluded_employee_ids.include?(row[:employee_id]) || readiness_blockers_by_employee_id.key?(row[:employee_id]) || row[:restore_client_hours_only] || row[:client_paid_leave_only]

        errors = RevelHoursValidation.errors(row)
        next if errors.empty?

        name = employees_by_id[row[:employee_id]]&.full_name
        raise ArgumentError, [ name, errors.pluck(:message).join(" ") ].compact.join(" — ")
      end

      # Fail before writing any source rows. A recurring bonus cannot stand in
      # for the period pay of a variable-salary employee on a regular run.
      missing_salary_names = employees_by_id.values.filter_map do |employee|
        next if excluded_employee_ids.include?(employee.id) || readiness_blockers_by_employee_id.key?(employee.id)
        next unless employee.payroll_compensation_on(pay_period.end_date).variable_salary? && pay_period.includes_base_salary?

        item = pay_period.payroll_items.find_by(employee_id: employee.id) || PayrollItem.new(pay_period: pay_period, employee: employee)
        source_period_pay = decimal_or_zero(rows_by_employee_id.dig(employee.id, :period_pay))
        employee.full_name if source_period_pay <= 0 && existing_manual_period_pay(item).blank?
      end
      if missing_salary_names.any?
        raise ArgumentError, "Enter Pay this period in the payroll worksheet for #{missing_salary_names.join(', ')}, then preview the import again. Nothing has been imported."
      end

      ActiveRecord::Base.transaction(requires_new: true) do
        matched.each do |row|
          employee_id = row[:employee_id]
          # Someone whose approved paid time off can't be paid is reported below
          # like any other row; taking it off always works.
          unpayable = Array(row[:client_paid_leave]).any? &&
            (excluded_employee_ids.include?(employee_id) || readiness_blockers_by_employee_id.key?(employee_id))
          if (row[:restore_client_hours_only] || row[:client_paid_leave_only]) && !unpayable
            change_client_hours_only!(row)
            results[:success] << { employee_id: employee_id, name: employees_by_id[employee_id]&.full_name }
            next
          end

          if excluded_employee_ids.include?(employee_id)
            results[:skipped] << {
              employee_id: employee_id,
              name: employees_by_id[employee_id]&.full_name,
              reason: "Excluded from this pay period"
            }
            next
          end

          employee = employees_by_id[employee_id]
          next unless employee

          if (readiness_blocker = readiness_blockers_by_employee_id[employee.id])
            results[:skipped] << {
              employee_id: employee.id,
              name: employee.full_name,
              reason: "Skipped — #{readiness_blocker.reason} Hours were not imported.",
              code: "employee_readiness_incomplete",
              missing_keys: readiness_blocker.missing_keys
            }
            next
          end

          payroll_item = pay_period.payroll_items.find_or_initialize_by(employee_id: employee.id)
          # Calculation resolves deduction mirrors before the first save, and they
          # must belong to this client; a blank company reads as ambiguous history.
          payroll_item.company_id ||= pay_period.company_id

          # Prevent silent overwrite of manual/non-import entries unless explicitly forced.
          overwrite_confirmed = force_overwrite && (confirmed_ids.nil? || confirmed_ids.include?(employee.id))
          if self.class.overwrite_required?(payroll_item, source_period_pay: row[:period_pay]) && !overwrite_confirmed
            results[:errors] << {
              employee_id: employee.id,
              name: employee.full_name,
              error: "Payroll item already exists (manual/non-import). Pass force_overwrite to replace."
            }
            next
          end

          begin
            applied = PayrollItem.transaction(requires_new: true) do
              new_paycheck = payroll_item.new_record?
              # Paid time off comes off first and goes back on last, so nothing
              # below can count or lose it. Without new worked hours, only the
              # client's has to.
              kept_leave = PayrollIntake::ClientPaidLeave.public_send(row[:workbook_only] ? :take_off! : :hold!, payroll_item)
              if row[:workbook_only]
                # A workbook can supply adjustments without owning the worked hours.
                payroll_item.hours_source_key ||= HoursSources::Write.source_for(payroll_item) || "manual"
              elsif !@hours_write.accept?(payroll_item, source: @hours_source,
                  reviewed_replace: overwrite_confirmed && self.class.overwrite_required?(payroll_item, source_period_pay: row[:period_pay]))
                results[:skipped] << { employee_id: employee.id, name: employee.full_name, code: "kept_saved_hours",
                  reason: HoursSources::Write::KEPT_SAVED_HOURS }
                # Keeping the worked hours says nothing about the paid time
                # off staff approved or took off in the same review.
                unless row.key?(:client_paid_leave)
                  PayrollIntake::ClientPaidLeave.keep_for_staff!(payroll_item)
                  next false
                end

                change_client_hours_only!(row.slice(:employee_id, :client_paid_leave, :client_paid_leave_submission))
                next true
              end
              # A scheduled loan's target moves with carries, waivers and other
              # runs, so the reviewed workbook match is reconciled again under
              # these locks before the paycheck is rebuilt.
              if (loan_change = scheduled_loan_change_since_review(employee, row))
                raise ArgumentError, "#{loan_change} Preview the import again before applying."
              end
              # Inside this row's savepoint, so a failing row rolls back its own
              # release. A direct #apply! with row errors still invalidates the
              # run below; apply_reviewed_import! rolls the whole apply back.
              release_frozen_lines!
              saved_rate = payroll_item.pay_rate
              hourly_throughout = hourly_before_and_now?(payroll_item, employee)
              apply_employment!(payroll_item, employee)
              apply_period_pay!(payroll_item, employee, row)

              # Keep emailed hours on workbook-only rows, even under force_overwrite.
              # Job allocations are rebuilt explicitly from the reviewed choice.
              unless row[:workbook_only]
                payroll_item.hours_worked = row[:regular_hours].to_f if row[:regular_hours]
                payroll_item.overtime_hours = row[:overtime_hours].to_f if row[:overtime_hours]
              end
              restore_client_hours_baseline!(payroll_item) if row[:workbook_only] && !row[:client_extra_hours]
              retained_hours = row[:workbook_only] && PayrollWageRateInput.source_locked?(payroll_item)
              # A workbook-only row says nothing about saved hours: tips or a
              # loan leave them, their jobs and their rates alone, unless staff
              # picked another job in the review or the person is no longer paid
              # by the hour. Extra hours belong only to their submitted job, not
              # to every allocation.
              keep_saved_hours = if row[:client_extra_hours]
                row[:workbook_only] && payroll_item.wage_rate_hours.any?
              else
                retained_hours || (row[:workbook_only] && hourly_throughout && saved_hours?(payroll_item) && !job_changed_in_review?(payroll_item, employee, row))
              end
              if !keep_saved_hours
                apply_wage_rate_choice!(payroll_item, employee, row)
              elsif !row[:client_extra_hours]
                keep_saved_rates = !reprice_after_raise!(payroll_item)
                payroll_item.pay_rate = saved_rate if keep_saved_rates
              end
              # The file's own hours. A later import compares them with the
              # saved row to find hours staff changed by hand. A workbook-only
              # row keeps the hours staff entered, so they are not recorded and
              # a later Revel PDF asks. The client's hours are noted beside them.
              recorded_hours = row[:workbook_only] ? hours_imported_before(payroll_item) : {
                "regular_hours" => payroll_item.hours_worked.to_d.to_s("F"),
                "overtime_hours" => payroll_item.overtime_hours.to_d.to_s("F")
              }
              if row[:client_extra_hours]
                apply_client_hours!(payroll_item, employee, row)
                # With no hours in the file, any that staff type differ from it.
                if recorded_hours.values_at("regular_hours", "overtime_hours").any? { |hours| hours.to_d.nonzero? }
                  added = row[:client_change_evidence].to_h.slice(:delta_regular_hours, :delta_overtime_hours)
                  recorded_hours = recorded_hours.merge("client_hours" => added.to_h { |field, hours| [ field.to_s.delete_prefix("delta_"), hours ] })
                end
              end
              missing_hours = row[:missing_revel_hours_with_deductions] == true
              payroll_item.custom_columns_data = payroll_item.custom_columns_data.to_h.merge(
                "missing_source_hours" => missing_hours,
                "mosa_missing_revel_hours" => missing_hours,
                "client_change_evidence" => row[:client_change_evidence],
                "imported_hours" => recorded_hours,
                "mosa_imported_hours" => recorded_hours
              )

              apply_source_amounts!(payroll_item, employee, row, tips_paid_out_from_tips: tips_paid_out_from_tips,
                preserve_source: retained_hours)
              TimeTracking::SourceEarningsConservation.validate!(payroll_item) if retained_hours

              # Calculate payroll (taxes, deductions, net pay)
              put_on_client_paid_leave!(payroll_item, row, kept_leave)
              payroll_item.calculate!(preserve_entered_pay_rates: keep_saved_hours == true && keep_saved_rates != false)
              if new_paycheck && row[:payroll_setup_only] && !row[:client_extra_hours] && !row[:period_pay]
                PayrollIntake::ClientPaidLeave.record_only_reason!(payroll_item)
              end
              true
            end

            results[:success] << { employee_id: employee.id, name: employee.full_name } if applied
          rescue ActiveRecord::Rollback, HoursSources::Write::Conflict
            raise
          rescue ActiveRecord::StatementInvalid
            # Let DB-level transaction errors abort cleanly; avoid PG::InFailedSqlTransaction cascades.
            raise
          rescue StandardError => e
            results[:errors] << { employee_id: employee.id, name: employee&.full_name, error: e.message }
          end
        end
      end

      # The parent pay-period lock owns the outer transaction. Keep the status
      # transition in that boundary so item writes cannot survive a failed state
      # transition or race a commit.
      if results[:errors].empty? && results[:success].any?
        pay_period.update!(
          status: "calculated",
          calculated_at: Time.current,
          calculated_by_id: actor&.id,
          approved_at: nil,
          approved_by_id: nil,
          intake_stale_at: nil,
          intake_stale_reason: nil,
          intake_stale_session: nil
        )
        PayrollReview::RevisionService.new(pay_period: pay_period, actor: actor).issue!
      elsif results[:errors].any?
        pay_period.association(:payroll_items).reset
        pay_period.invalidate_calculation!(reason: "Payroll import calculation returned employee errors. Resolve them and calculate again before approval.")
      end

      results
    end

    # Changes a client's reviewed hours on a saved paycheck and nothing else.
    def change_client_hours_only!(row)
      item = pay_period.payroll_items.find_by!(employee_id: row[:employee_id])
      release_frozen_lines!
      only_reason = PayrollIntake::ClientPaidLeave.only_reason?(item)
      kept_leave = PayrollIntake::ClientPaidLeave.take_off!(item)
      if row[:restore_client_hours_only]
        restore_client_hours_baseline!(item)
        item.custom_columns_data = item.custom_columns_data.to_h.merge("client_change_evidence" => nil)
      end
      put_on_client_paid_leave!(item, row, kept_leave)
      item.calculate!(preserve_entered_pay_rates: true)
      PayrollIntake::ClientPaidLeave.record_only_reason!(item) if only_reason
    end

    # What this review approved; an import with no client review keeps what an
    # earlier one approved.
    def put_on_client_paid_leave!(item, row, kept_leave)
      decided = row.key?(:client_paid_leave)
      PayrollIntake::ClientPaidLeave.put_back!(item, kept_leave) if kept_leave && !(decided && kept_leave["owner"] == "client")
      return unless decided

      PayrollIntake::ClientPaidLeave.put_on!(item, entries: row[:client_paid_leave], **row.fetch(:client_paid_leave_submission, { submission_id: nil, revision: nil }))
    end

    def build_excel_lookup(excel_records, matcher, employees_by_id)
      lookup = {}
      unmatched_names = []
      low_confidence_matches = []

      excel_records.each do |row|
        match = if row[:employee_id].present?
          employee = employees_by_id[row[:employee_id].to_i]
          employee && { employee_id: employee.id, confidence: 1.0, matched_name: employee.full_name, method: "employee_id" }
        else
          matcher.match_excel_name(row[:last_name], row[:first_name])
        end
        source_name = [ row[:first_name], row[:last_name] ].compact.join(" ").strip
        source_name = row[:employee_name].presence || source_name

        unless match
          unmatched_names << source_name
          next
        end

        employee = employees_by_id[match[:employee_id]]
        if employee && low_confidence?(match)
          low_confidence_matches << build_match_review("Tips/loans workbook", source_name, employee, match)
        end

        existing = lookup[match[:employee_id]]
        lookup[match[:employee_id]] = existing ? merge_excel_rows(existing, row) : row.dup
      end

      {
        by_employee_id: lookup,
        unmatched_names: unmatched_names.uniq,
        low_confidence_matches: low_confidence_matches
      }
    end

    def merge_excel_rows(existing, incoming)
      if existing.key?(:bonus) && incoming.key?(:bonus)
        raise ArgumentError, "Multiple bonus rows matched the same employee. Combine them into one approved amount."
      end

      {
        **(existing.key?(:bonus) ? { bonus: existing[:bonus] } : incoming.slice(:bonus)),
        last_name: existing[:last_name] || incoming[:last_name],
        first_name: existing[:first_name] || incoming[:first_name],
        total_tips: existing[:total_tips].to_f + incoming[:total_tips].to_f,
        tips_boh: existing[:tips_boh].to_f + incoming[:tips_boh].to_f,
        tips_foh: existing[:tips_foh].to_f + incoming[:tips_foh].to_f,
        loan_deduction: existing[:loan_deduction].to_f + incoming[:loan_deduction].to_f,
        one_payroll_deduction: existing[:one_payroll_deduction].to_f + incoming[:one_payroll_deduction].to_f,
        recurring_loan_deduction: existing[:recurring_loan_deduction].to_f + incoming[:recurring_loan_deduction].to_f,
        installment_beginning_balance: [ existing[:installment_beginning_balance].to_f, incoming[:installment_beginning_balance].to_f ].max,
        installment_new_amount: existing[:installment_new_amount].to_f + incoming[:installment_new_amount].to_f,
        installment_payment: existing[:installment_payment].to_f + incoming[:installment_payment].to_f,
        installment_estimated_ending_balance: [ existing[:installment_estimated_ending_balance].to_f, incoming[:installment_estimated_ending_balance].to_f ].max,
        installment_row_count: existing[:installment_row_count].to_i + incoming[:installment_row_count].to_i,
        tips_already_paid: merge_optional_boolean(existing[:tips_already_paid], incoming[:tips_already_paid]),
        tip_pool: merge_tip_pool(existing[:tip_pool], incoming[:tip_pool]),
        period_pay: merge_period_pay(existing[:period_pay], incoming[:period_pay]),
        period_pay_evidence: existing[:period_pay_evidence] || incoming[:period_pay_evidence],
        payroll_components: merge_payroll_components(existing[:payroll_components], incoming[:payroll_components])
      }
    end

    def merge_optional_boolean(existing_value, incoming_value)
      values = [ existing_value, incoming_value ].compact.uniq
      raise ArgumentError, "Conflicting tip payout answers matched the same employee." if values.many?

      values.first
    end

    def merge_tip_pool(existing_pool, incoming_pool)
      return incoming_pool if existing_pool.blank?
      return existing_pool if incoming_pool.blank? || incoming_pool == existing_pool

      "mixed"
    end

    def merge_period_pay(existing_value, incoming_value)
      values = [ existing_value, incoming_value ].compact.map { |value| decimal_or_zero(value) }.uniq
      raise ArgumentError, "Multiple period-pay rows matched the same employee. Keep one explicit amount per person." if values.many?

      values.first
    end

    def merge_payroll_components(existing, incoming)
      components = Array(existing) + Array(incoming)
      duplicates = components.group_by do |component|
        data = component.to_h.with_indifferent_access
        [ data[:label].to_s.downcase, data[:tax_treatment].to_s ]
      end.select { |_key, rows| rows.many? }
      raise ArgumentError, "Multiple one-time component rows matched the same employee and label." if duplicates.any?

      components
    end

    def build_preview_row(pdf_row, employee, match, excel_data)
      existing_item = pay_period.payroll_items.find_by(employee_id: employee.id)
      saved_hours = existing_item if pdf_row.nil?
      loan_reconciliation = LoanReconciliation.new(
        employee: employee,
        pay_date: pay_period.pay_date,
        pay_period: pay_period,
        source_row: excel_data || {}
      ).call
      source_bonus = excel_data&.dig(:bonus)
      retained_bonus = existing_item && PayrollBonusInput.manual?(existing_item)
      row = {
        **WageRateChoice.new(employee: employee, pay_period: pay_period).preview(paycheck: saved_hours),
        workbook_only: pdf_row.nil?,
        missing_revel_hours_with_deductions: pdf_row.nil? && (
          loan_reconciliation.fetch(:direct_loan_deduction).positive? ||
          Array(loan_reconciliation[:matches]).any? || configured_loan_due?(employee) ||
          Array(excel_data&.dig(:payroll_components)).any? { |component| component.to_h.with_indifferent_access[:kind] == "deduction" }
        ),
        bonus: source_bonus,
        current_bonus: existing_item&.bonus&.to_f || 0.0,
        effective_bonus: retained_bonus || source_bonus.nil? ? (existing_item&.bonus&.to_f || 0.0) : source_bonus.to_f,
        bonus_keeps_manual: !!retained_bonus,
        employee_id: employee.id,
        employee_name: employee.full_name,
        employment_type: employee.payroll_compensation_on(pay_period.end_date).employment_type,
        period_pay_required: employee.payroll_compensation_on(pay_period.end_date).variable_salary? && pay_period.includes_base_salary?,
        # Keep the authoritative workbook value and its evidence in the
        # server-retained preview. `current_period_pay` is presentation data;
        # apply! must receive the original amount and proof after the browser
        # review round trip.
        period_pay: excel_data&.dig(:period_pay),
        period_pay_evidence: excel_data&.dig(:period_pay_evidence),
        current_period_pay: source_period_pay(excel_data) || existing_manual_period_pay(existing_item),
        period_pay_source: source_period_pay(excel_data) ? "change_workbook" : (existing_manual_period_pay(existing_item).present? ? "payroll_worksheet" : nil),
        period_pay_missing: period_pay_missing?(employee, existing_item, excel_data),
        overwrite_required: self.class.overwrite_required?(existing_item, source_period_pay: excel_data&.dig(:period_pay)),
        pay_rate: employee.payroll_rate_on(pay_period.end_date).to_f,
        confidence: match[:confidence],
        matched_name: match[:matched_name],
        # PDF data
        regular_hours: pdf_row&.dig(:regular_hours) || 0.0,
        overtime_hours: pdf_row&.dig(:overtime_hours) || 0.0,
        doubletime_hours: pdf_row&.dig(:doubletime_hours)&.to_d || 0.to_d,
        doubletime_pay: pdf_row&.dig(:doubletime_pay)&.to_d || 0.to_d,
        total_hours: pdf_row&.dig(:total_hours) || 0.0,
        unreadable_hours: pdf_row&.dig(:unreadable_hours) == true,
        pdf_employee_name: pdf_row&.dig(:employee_name),
        # Excel data
        total_tips: excel_data&.dig(:total_tips) || 0.0,
        tips_boh: excel_data&.dig(:tips_boh) || 0.0,
        tips_foh: excel_data&.dig(:tips_foh) || 0.0,
        tips_already_paid: excel_data&.dig(:tips_already_paid),
        tip_pool: excel_data&.dig(:tip_pool),
        loan_deduction: loan_reconciliation.fetch(:direct_loan_deduction).to_f,
        one_payroll_deduction: excel_data&.dig(:one_payroll_deduction) || 0.0,
        recurring_loan_deduction: excel_data&.dig(:recurring_loan_deduction) || 0.0,
        installment_beginning_balance: excel_data&.dig(:installment_beginning_balance) || 0.0,
        installment_new_amount: excel_data&.dig(:installment_new_amount) || 0.0,
        installment_payment: excel_data&.dig(:installment_payment) || 0.0,
        installment_estimated_ending_balance: excel_data&.dig(:installment_estimated_ending_balance) || 0.0,
        loan_reconciliation_matches: loan_reconciliation.fetch(:matches),
        loan_reconciliation_errors: loan_reconciliation.fetch(:errors),
        loan_reconciliation_warnings: loan_reconciliation.fetch(:warnings),
        installment_loan_setup: loan_reconciliation[:installment_setup],
        payroll_components: Array(excel_data&.dig(:payroll_components))
      }

      row
    end

    # Job rates as they stand on the pay period end date (M3-4).
    def period_wage_rates(employee)
      employee.wage_rates_on(pay_period.end_date)
    end

    def apply_wage_rate_choice!(item, employee, row)
      choice = WageRateChoice.new(employee: employee, pay_period: pay_period).preview
      if row[:wage_rate_options].present? || choice[:wage_rate_options].present?
        selected_id = row[:selected_wage_rate_id]
        rate = period_wage_rates(employee).find { |candidate| candidate.id.to_s == selected_id.to_s }
        raise ArgumentError, "Choose an active job and rate for #{employee.full_name}, then apply again." unless rate

        reviewed = Array(row[:wage_rate_options]).find { |option| option[:id].to_s == selected_id.to_s }
        unless reviewed && reviewed[:rate].to_d == rate.rate
          raise ArgumentError, "Saved job rates changed for #{employee.full_name}. Preview again before applying."
        end

        item.wage_rate_hours = [ {
          employee_wage_rate_id: rate.id, label: rate.label, rate: rate.rate.to_f,
          regular_hours: item.hours_worked.to_f, overtime_hours: item.overtime_hours.to_f,
          holiday_hours: item.holiday_hours.to_f, pto_hours: item.pto_hours.to_f,
          is_primary: rate.is_primary, active: true
        } ]
        item.custom_columns_data = item.custom_columns_data.to_h.merge(
          "mosa_wage_rate_choice" => { "employee_wage_rate_id" => rate.id,
            "default_source" => row[:wage_rate_default_source], "default_pay_period_id" => row[:wage_rate_default_pay_period_id],
            "primary_job_fallback" => row[:wage_rate_needs_review] == true }
        )
      else
        # Single-rate calculations keep using the profile rate. Stale saved
        # allocations must not replace the newly imported hours.
        item.clear_wage_rate_hours!
      end
    end

    def apply_client_hours!(item, employee, row)
      PayrollIntake::ClientChangeApplier.new(pay_period: pay_period).apply_client_hours!(item, employee, row)
    end

    def restore_client_hours_baseline!(item)
      PayrollIntake::ClientChangeApplier.new(pay_period: pay_period).restore_client_hours_baseline!(item)
    end

    def configured_loan_due?(employee)
      return false unless pay_period.recurring_items_enabled?

      loans = employee.employee_loans.to_a
      return true if loans.any? do |loan|
        loan.active? && loan.repayment_schedule_active_on?(pay_period.pay_date) &&
          loan.scheduled_payment_for(pay_date: pay_period.pay_date, requested_amount: LoanSchedules.import_request(loan),
            pay_period: pay_period).positive?
      end
      return true if employee.employee_deductions.active.includes(:deduction_type).any? do |deduction|
        deduction.deduction_type.active? && deduction.deduction_type.loan? && deduction.amount.positive? &&
          loans.none? { |loan| loan.deduction_type_id == deduction.deduction_type_id }
      end

      employee.employee_payroll_fields.active.effective_on(pay_period.pay_date).includes(:payroll_field_definition).any? do |assignment|
        definition = assignment.payroll_field_definition
        # A $1 probe rounds small percentages to zero, so check the configured percentage.
        configured = if definition.amount_type == "percentage"
          (assignment.percentage.presence || definition.default_percentage || 0).to_d.positive?
        else
          assignment.effective_amount_for(1).positive?
        end
        assignment.employee_loan_id.nil? && definition.active? && definition.category == "loan" && configured
      end
    end

    def source_period_pay(excel_data)
      value = excel_data&.dig(:period_pay)
      decimal_or_zero(value).positive? ? decimal_or_zero(value).to_s("F") : nil
    end

    def period_pay_missing?(employee, existing_item, excel_data)
      return false unless employee.payroll_compensation_on(pay_period.end_date).variable_salary? && pay_period.includes_base_salary?

      source_period_pay(excel_data).blank? &&
        existing_manual_period_pay(existing_item).blank?
    end

    def existing_manual_period_pay(payroll_item)
      return if payroll_item.blank? || payroll_item.salary_override.to_d <= 0

      evidence = payroll_item.custom_columns_data.to_h["period_pay_evidence"].to_h
      return if %w[mosa_change_workbook client_submission].include?(evidence["source_type"])

      payroll_item.salary_override.to_d.to_s("F")
    end

    def apply_period_pay!(payroll_item, employee, row)
      PayrollIntake::ClientChangeApplier.new(pay_period: pay_period).apply_period_pay!(payroll_item, employee, row)
    end

    def apply_imported_components!(payroll_item, components)
      PayrollIntake::ComponentApplier.new(pay_period: pay_period).apply!(payroll_item, components)
    end

    def validate_component!(component)
      PayrollIntake::ComponentApplier.new(pay_period: pay_period).validate!(component)
    end

    def decimal_or_zero(value)
      BigDecimal(value.to_s, exception: false)&.round(2) || 0.to_d
    end

    def iso_date(value)
      Date.iso8601(value.to_s)
    rescue Date::Error
      nil
    end

    def low_confidence?(match)
      match[:confidence].to_f < 1.0
    end

    def build_match_review(source, source_name, employee, match)
      {
        source: source,
        source_name: source_name,
        employee_id: employee.id,
        employee_name: employee.full_name,
        confidence: match[:confidence]
      }
    end
  end
end
