# frozen_string_literal: true

require "bigdecimal"
require "set"

module PayrollIntake
  # Unified apply orchestrator for all payroll intake adapters:
  # - Cornerstone universal workbook (`cornerstone_workbook`)
  # - Spike Coffee Roasters email (`spike_email`)
  # - Reviewed-hours packages such as MoSa Revel (`mosa_revel`) via
  #   `#apply_reviewed_import!`
  class ApplyService
    # A saved paycheck row this source did not write (another import, such
    # as a POS import, or a manual entry). Apply refuses to replace it until
    # staff confirm, and import review uses the same rule to ask first.
    def self.replaces_other_source?(payroll_item, source_type)
      return false unless payroll_item&.persisted?
      return false if payroll_item.imported_by?(source_type)

      !legacy_workbook_adjustment?(payroll_item, source_type)
    end

    def self.legacy_workbook_adjustment?(item, source_type)
      return false unless source_type == "cornerstone_workbook" && item.imported_by?("mosa_revel")

      # Client-only workbook rows went through the MoSa changes writer on main.
      # The original submission document identifies the adjustment's adapter.
      submission_id = item.custom_columns_data.to_h.dig("client_change_evidence", "submission_id") ||
        item.custom_columns_data.to_h.dig("period_pay_evidence", "submission_id")
      submission_id.present? && PayrollSubmissionDocument.exists?(
        company_id: item.company_id, payroll_submission_id: submission_id, role: "payroll_workbook"
      )
    end

    # `overwrite_employee_ids` names the people staff confirmed in review.
    # When given, `force_overwrite` covers only them, so a row that started
    # needing the confirmation after the review was shown is still refused.
    # `worksheet_expectation` carries the B-06 worksheet draft versions staff
    # confirmed against (PayPeriodWorksheetDrafts.expectation).
    def initialize(session:, row_overrides: [], actor: nil, force_overwrite: false, acknowledge_warnings: false,
                   overwrite_employee_ids: nil, hours_write: nil, worksheet_expectation: nil, high_hours_confirmations: {})
      @session = session
      # Row id => the exact regular, overtime and holiday hours staff confirmed (PayrollHoursLimit.question).
      @high_hours_confirmations = if high_hours_confirmations.respond_to?(:to_unsafe_h)
        high_hours_confirmations.to_unsafe_h
      else
        high_hours_confirmations.is_a?(Hash) ? high_hours_confirmations : {}
      end
      @worksheet_expectation = worksheet_expectation
      @pay_period = session.pay_period
      @company = session.company
      @row_overrides = Array(row_overrides)
      @actor = actor
      @hours_write = hours_write || HoursSources::Write.new(actor: actor)
      @force_overwrite = force_overwrite
      @overwrite_employee_ids = overwrite_employee_ids&.map(&:to_i)&.to_set
      @acknowledge_warnings = ActiveModel::Type::Boolean.new.cast(acknowledge_warnings)
    end

    def call
      raise ArgumentError, "Cannot apply to a non-editable pay period" unless pay_period.can_edit?
      raise ArgumentError, "Only previewed payroll intake sessions can be applied" unless session.applyable?
      PayrollIntake::SourcePackageVerifier.new(session: session).verify!

      results = { applied: [], skipped: [], errors: [] }

      # Organization -> Company -> payroll.firm_ops switch -> pay run.
      PayPeriodWorksheetDrafts.with_lock(pay_period, actor: actor) do |worksheet_drafts|
        raise ArgumentError, "Cannot apply to a non-editable pay period" unless pay_period.can_edit?
        if pay_period.pending_portal_submission? ||
          PayrollImportRecord.where(payroll_intake_session_id: session.id).joins(:submission_imports).exists? ||
          session.documents.where.not(payroll_submission_document_id: nil).exists?
          raise ArgumentError, "Review portal sources through the payroll file import review before applying"
        end
        PayrollSubmissions::Raises.refuse_import_while_waiting!(pay_period)

        excluded_employee_ids = pay_period.pay_period_excluded_employees.pluck(:employee_id).to_set

        session.with_lock(requires_new: true) do
          raise ArgumentError, "Only previewed payroll intake sessions can be applied" unless session.applyable?
          validate_workweek_snapshot!

          disposition_plan = PayrollIntake::DispositionPlan.new(
            session: session,
            row_overrides: row_overrides,
            actor: actor
          ).validate!
          decisions = disposition_plan.decisions
          duplicate_employee_ids = duplicate_employee_ids_for(decisions, excluded_employee_ids)
          worksheet_touched = worksheet_touched_for(decisions, excluded_employee_ids)
          # Check before writing: a refused import changes nothing.
          worksheet_drafts.check_change!(touched: worksheet_touched, expectation: @worksheet_expectation)

          decisions.each do |decision|
            row = decision.row
            override = decision.override
            unless decision.included?
              disposition_plan.apply!(decision, status: "skipped")
              results[:skipped] << {
                row_id: row.id,
                source_employee_name: row.source_employee_name,
                reason: decision.disposition,
                target_pay_period_id: decision.target_pay_period&.id
              }
              next
            end

            if row.warnings_payload.any? && !acknowledged?(override)
              results[:errors] << { row_id: row.id, source_employee_name: row.source_employee_name, error: "Review or acknowledge row warnings before applying." }
              next
            end

            employee = employee_for(row, override)
            unless employee
              results[:errors] << { row_id: row.id, source_employee_name: row.source_employee_name, error: "Employee mapping required" }
              next
            end

            if excluded_employee_ids.include?(employee.id)
              results[:errors] << {
                row_id: row.id,
                employee_id: employee.id,
                source_employee_name: row.source_employee_name,
                error: "This employee is excluded from the pay period. Choose Excluded and record why."
              }
              next
            end

            if duplicate_employee_ids.include?(employee.id)
              results[:errors] << { row_id: row.id, employee_id: employee.id, source_employee_name: row.source_employee_name, error: "Multiple included intake rows map to #{employee.full_name}. Exclude or remap duplicates before applying." }
              next
            end

            existing_item = pay_period.payroll_items.find_by(employee_id: employee.id)
            if (readiness_blocker = PayrollReadinessPolicy.readiness_blocker_for(pay_period: pay_period, employee: employee, payroll_item: existing_item))
              disposition_plan.apply!(decision, status: "skipped")
              results[:skipped] << {
                row_id: row.id,
                employee_id: employee.id,
                name: employee.full_name,
                source_employee_name: row.source_employee_name,
                reason: "Skipped — #{readiness_blocker.reason} Hours were not imported.",
                code: "employee_readiness_incomplete",
                missing_keys: readiness_blocker.missing_keys
              }
              next
            end

            unresolved_errors = unresolved_validation_errors(row, override, employee)
            if unresolved_errors.any?
              results[:errors] << {
                row_id: row.id,
                employee_id: employee.id,
                source_employee_name: row.source_employee_name,
                error: unresolved_errors.join(" ")
              }
              next
            end

            values = validated_values_for(row, override)
            if values[:tips_paid_out].positive? && values[:reported_tips] < values[:tips_paid_out]
              values[:reported_tips] = values[:tips_paid_out]
            end
            validate_contractor_fields!(employee, values)

            payroll_item = pay_period.payroll_items.lock.find_or_initialize_by(employee_id: employee.id)
            overwrite_error = overwrite_error_for(payroll_item, pto_hours: values[:pto_hours])
            if overwrite_error
              results[:errors] << { row_id: row.id, employee_id: employee.id, source_employee_name: row.source_employee_name, error: overwrite_error }
              next
            end

            if payroll_item.variable_salary_missing?
              results[:errors] << { row_id: row.id, employee_id: employee.id, source_employee_name: row.source_employee_name, error: "Enter this employee's variable salary amount before applying payroll intake." }
              next
            end

            if (hours_error = hours_limit_error(row, override, employee, payroll_item, values))
              results[:errors] << hours_error
              next
            end

            held_leave = PayrollIntake::ClientPaidLeave.hold!(payroll_item)
            unless @hours_write.accept?(payroll_item, source: session.source_type,
                reviewed_replace: reviewed_replace?(payroll_item))
              PayrollIntake::ClientPaidLeave.keep_for_staff!(payroll_item)
              disposition_plan.apply!(decision, status: "skipped")
              results[:skipped] << { row_id: row.id, employee_id: employee.id, name: employee.full_name,
                reason: HoursSources::Write::KEPT_SAVED_HOURS }
              next
            end

            # This row is about to be built and calculated. Recalculation
            # rewrites scheduled loan lines, which an approved run freezes.
            # A rolled-back or all-skipped apply keeps the approval.
            PayrollFrozenLines.release!(pay_period, reason: "Payroll intake was applied after approval.")
            apply_values!(payroll_item, employee, values, held_leave: held_leave)
            row.update!(
              employee: employee,
              applied_payroll_item: payroll_item,
              status: "applied",
              excluded: false,
              staff_overrides: override,
              week1_hours: values[:week1_hours],
              week2_hours: values[:week2_hours],
              regular_hours: values[:regular_hours],
              overtime_hours: values[:overtime_hours],
              week1_tips: values[:week1_tips],
              week2_tips: values[:week2_tips],
              reported_tips: values[:reported_tips],
              tips_paid_out: values[:tips_paid_out],
              loan_deduction: values[:loan_deduction],
              validation_errors: []
            )
            disposition_plan.apply!(
              decision,
              status: "applied",
              employee: employee,
              payroll_item: payroll_item,
              staff_overrides: override
            )

            results[:applied] << {
              row_id: row.id,
              employee_id: employee.id,
              employee_name: employee.full_name,
              regular_hours: payroll_item.hours_worked.to_f,
              overtime_hours: payroll_item.overtime_hours.to_f,
              pto_hours: payroll_item.pto_hours.to_f,
              holiday_hours: payroll_item.holiday_hours.to_f,
              reported_tips: payroll_item.reported_tips.to_f,
              tips_paid_out: payroll_item.tips_paid_out.to_f,
              bonus: payroll_item.bonus.to_f,
              loan_deduction: payroll_item.loan_deduction.to_f
            }
          rescue ActiveRecord::RecordInvalid, ArgumentError => e
            results[:errors] << { row_id: row.id, source_employee_name: row.source_employee_name, error: e.message }
          end

          raise ActiveRecord::Rollback if results[:errors].any?

          if results[:applied].any?
            update_pay_period_after_apply!
            applied_ids = results[:applied].map { |row| row[:employee_id] }.to_set
            worksheet_drafts.preserve_through_change!(touched: worksheet_touched.select { |employee_id, _| applied_ids.include?(employee_id) },
              expectation: @worksheet_expectation)
          else
            pay_period.clear_intake_stale! if pay_period.intake_stale_session_id == session.id
            worksheet_drafts.preserve_through_change!(touched: {}, expectation: @worksheet_expectation) unless worksheet_drafts.firm_ops_on?
          end
          finalize_session_after_apply!
        end
      end

      results
    end

    # Unified reviewed-package apply path (used by PayrollImportsController#apply
    # for MoSa Revel and any reviewed-hours descriptor adapter). The caller holds
    # the outer Company + PayPeriod lock via `with_import_lock`.
    def apply_reviewed_import!(import_record:, matched_data:, disposition_plan:, tips_paid_out_from_tips:,
                               selection: nil, client_changes: nil, source_waivers: [], hand_edited_hours: [],
                               unpaid_owners: {}, confirm_hours_for: nil)
      raise ArgumentError, "Cannot apply to a non-editable pay period" unless pay_period.can_edit?
      raise ArgumentError, "Only previewed payroll intake sessions can be applied" unless session.applyable?
      session.documents.in_package_order.each do |document|
        ClientDocumentScanner.ensure_allowed!(document, purpose: :intake) if document.storage_reference.present?
      end

      results = { success: [], skipped: [], errors: [] }
      applied = false

      ActiveRecord::Base.transaction(requires_new: true) do
        # Company, then pay period: the order with_import_lock and
        # ImportService#apply! take. The caller usually holds both already.
        Company.lock.find(company.id)
        pay_period.lock!
        # Re-check after the reload: a commit can land between the guard
        # above and this lock.
        raise ArgumentError, "Cannot apply to a non-editable pay period" unless pay_period.can_edit?
        if universal_workbook?
          session.lock!
          raise ArgumentError, "Only previewed payroll intake sessions can be applied" unless session.applyable?
        end

        # This selection resolves the pending-source gate only inside the
        # same transaction as successful calculation/apply. Any failure
        # rolls it back along with every payroll row and status event.
        selection.period.save! if selection && selection.period.changed?
        selection&.save! if selection&.new_record?
        selection&.update!(applied_at: Time.current)
        client_changes&.apply_period_decisions!(actor: actor)
        hours_before = pay_period.payroll_items.to_h { |item| [ item.employee_id, PayrollHoursLimit.hours_of(item) ] }

        if universal_workbook?
          validate_workweek_snapshot!
          apply_universal_workbook_reviewed_decisions!(
            matched_data: matched_data,
            disposition_plan: disposition_plan,
            unpaid_owners: unpaid_owners,
            tips_paid_out_from_tips: tips_paid_out_from_tips,
            results: results
          )
          refuse_missing_paid_leave!(client_changes, results)
          refuse_impossible_hours!(results, hours_before)
          raise ActiveRecord::Rollback if results[:errors].any?
          confirm_reviewed_extra_hours!(client_changes, results, hours_before, confirm_hours_for)

          import_record.update!(
            status: "applied",
            validation_errors: [],
            import_origin: PayrollIntake::ImportOrigin.build(
              session: session,
              portal_submission: selection&.payroll_submission,
              replaced_hand_edited_hours: hand_edited_hours.any?
            ),
            raw_data: import_record.raw_data.to_h.merge(
              "client_change_decisions" => client_changes&.review_decisions || [],
              "source_waivers" => source_waivers,
              "replaced_hand_edited_hours" => hand_edited_hours
            )
          )

          if results[:success].any?
            update_pay_period_after_apply!
          elsif pay_period.intake_stale_session_id == session.id
            pay_period.clear_intake_stale!
          end
          finalize_session_after_apply!

          if selection
            record_portal_selection_applied!(
              selection: selection,
              client_changes: client_changes,
              import_record: import_record
            )
          end

          applied = true
        else
          if matched_data.any?
            service = PayrollImport::ImportService.new(pay_period, actor: actor, hours_write: @hours_write, source: session.source_type)
            results = service.apply!(
              matched: matched_data,
              force_overwrite: force_overwrite,
              tips_paid_out_from_tips: tips_paid_out_from_tips,
              overwrite_employee_ids: overwrite_employee_ids&.to_a
            )
          end
          refuse_missing_paid_leave!(client_changes, results)
          refuse_impossible_hours!(results, hours_before)
          raise ActiveRecord::Rollback if results[:errors].any?
          confirm_reviewed_extra_hours!(client_changes, results, hours_before, confirm_hours_for)

          import_record.update!(
            status: "applied",
            validation_errors: [],
            import_origin: PayrollIntake::ImportOrigin.build(
              session: session,
              portal_submission: selection&.payroll_submission,
              replaced_hand_edited_hours: hand_edited_hours.any?
            ),
            raw_data: import_record.raw_data.to_h.merge(
              "client_change_decisions" => client_changes&.review_decisions || [],
              "source_waivers" => source_waivers,
              "replaced_hand_edited_hours" => hand_edited_hours
            )
          )

          skipped_employee_ids = Array(results[:skipped])
            .select { |entry| entry[:code].in?(%w[employee_readiness_incomplete kept_saved_hours]) }
            .map { |entry| entry[:employee_id].to_i }
            .to_set

          disposition_plan.decisions.each do |decision|
            if decision.included? && unpaid_owners.key?(decision.row.employee_id)
              decision.disposition = "excluded"
              decision.reason = unpaid_owners[decision.row.employee_id]
            end
            if decision.included? && skipped_employee_ids.include?(decision.row.employee_id.to_i)
              disposition_plan.apply!(decision, status: "skipped")
            elsif decision.included?
              payroll_item = pay_period.payroll_items.find_by!(employee_id: decision.row.employee_id)
              disposition_plan.apply!(
                decision,
                status: "applied",
                employee: decision.row.employee,
                payroll_item: payroll_item
              )
            else
              disposition_plan.apply!(decision, status: "skipped")
              results[:skipped] << {
                employee_id: decision.row.employee_id,
                name: decision.row.source_employee_name,
                reason: decision.reason
              }
            end
          end

          finalize_session_after_apply!
          pay_period.clear_intake_stale! if pay_period.intake_stale_session_id == session.id

          if selection
            record_portal_selection_applied!(
              selection: selection,
              client_changes: client_changes,
              import_record: import_record
            )
          end

          applied = true
        end
      end

      { applied: applied, results: results }
    end

    private

    attr_reader :session, :pay_period, :company, :row_overrides, :actor, :force_overwrite, :acknowledge_warnings,
                :overwrite_employee_ids

    def descriptor
      @descriptor ||= PayrollIntake::Registry.find(session.source_type)
    end

    def universal_workbook?
      session.source_type == "cornerstone_workbook"
    end

    def resolved_pay_frequency
      @resolved_pay_frequency ||= PayrollIntake::WorkweekEvidence.pay_frequency_for(
        pay_period: pay_period,
        company: company
      )
    end

    def validate_workweek_snapshot!
      PayrollIntake::WorkweekEvidence.new(
        pay_period: pay_period,
        allow_misaligned: effective_settings.allow_misaligned_workweek?,
        overtime_mode: effective_settings.overtime_mode,
        workweek_alignment: effective_settings.workweek_alignment
      ).validate_snapshot!(
        session.evidence_snapshot.to_h["workweek"]
      )
    end

    def finalize_session_after_apply!
      session.mark_reviewed!(actor: actor) if session.status == "previewed"
      session.mark_applied!(actor: actor)
    end

    def record_portal_selection_applied!(selection:, client_changes:, import_record:)
      period = selection.period
      client_changes.record_sent_paid_leave!
      # Keep Imported tied to the actual selected revision; choosing
      # an old source does not label the newer files as imported.
      review_notes = client_changes.review_decisions.select { |row| %w[decline no_pay stale_none].include?(row[:decision]) }
        .map do |row|
          next row[:reason] if row[:decision] == "stale_none"

          "#{row[:employee_name] || 'Missing employee'}: #{row[:decision] == 'no_pay' ? 'No pay this period' : "Don't apply"} — #{row[:reason]}"
        end
      period.transition!(
        "import",
        actor: actor,
        submission: selection.payroll_submission,
        note: ([ "Imported revision #{selection.payroll_submission.revision} into payroll review." ] + review_notes).join(" ")
      )
      PayrollSubmissions::Audit.record!(
        actor: actor,
        period: period,
        action: "payroll_submission_periods#import",
        metadata: {
          pay_period_id: pay_period.id,
          submission_id: selection.payroll_submission_id,
          current_submission_id: selection.current_submission_id,
          superseded_reason: selection.superseded_reason,
          source_route: selection.source_route,
          staff_workbook_document_id: selection.staff_workbook_document_id,
          client_change_decisions: client_changes.review_decisions,
          import_id: import_record.id,
          source_package_id: session.id
        }
      )
      PortalNotifications.payroll_period!(
        "payroll_submission_imported",
        period: period,
        actor: actor,
        dedupe: "import:#{import_record.id}",
        metadata: {
          submission_id: selection.payroll_submission_id,
          revision: selection.payroll_submission.revision
        }
      )
    end

    def acknowledged?(override)
      acknowledge_warnings || ActiveModel::Type::Boolean.new.cast(override[:acknowledge_warnings])
    end

    def employee_for(row, override)
      employee_id = if descriptor&.employee_match == "employee_id"
        row.employee_id
      else
        override[:employee_id].presence || row.employee_id
      end
      return nil if employee_id.blank?

      Employee.active.find_by(id: employee_id, company_id: company.id)
    end

    # Worksheet draft fields each included row will write, by employee. Rows
    # the apply skips (excluded or not ready for payroll) are left out.
    def worksheet_touched_for(decisions, excluded_employee_ids)
      items = pay_period.payroll_items.index_by(&:employee_id)
      decisions.each_with_object({}) do |decision, touched|
        next unless decision.included?

        employee = employee_for(decision.row, decision.override)
        next if employee.blank? || excluded_employee_ids.include?(employee.id)
        next if PayrollReadinessPolicy.readiness_blocker_for(pay_period: pay_period, employee: employee, payroll_item: items[employee.id])

        components = decision.row.source_payload.to_h["payroll_components"]
        touched[employee.id] = PayPeriodWorksheetDrafts.intake_fields(components)
      end
    end

    def duplicate_employee_ids_for(decisions, excluded_employee_ids)
      mapped_employee_ids = decisions.filter_map do |decision|
        next unless decision.included?

        employee = employee_for(decision.row, decision.override)
        next if employee.blank? || excluded_employee_ids.include?(employee.id)

        employee.id
      end

      mapped_employee_ids.tally.select { |_employee_id, count| count > 1 }.keys.to_set
    end

    def values_for(row, override)
      payload = row.source_payload.to_h
      raw_bonus = if override.key?(:bonus)
        override[:bonus]
      elsif payload.key?("bonus")
        payload["bonus"]
      end

      {
        regular_hours: decimal_override(override, :regular_hours, row.regular_hours),
        overtime_hours: decimal_override(override, :overtime_hours, row.overtime_hours),
        week1_hours: decimal_override(override, :week1_hours, row.week1_hours),
        week2_hours: decimal_override(override, :week2_hours, row.week2_hours),
        pto_hours: decimal_override(override, :pto_hours, payload["pto_hours"].presence || 0),
        holiday_hours: decimal_override(override, :holiday_hours, payload["holiday_hours"].presence || 0),
        week1_tips: decimal_override(override, :week1_tips, row.week1_tips),
        week2_tips: decimal_override(override, :week2_tips, row.week2_tips),
        reported_tips: decimal_override(override, :reported_tips, row.reported_tips),
        tips_paid_out: decimal_override(override, :tips_paid_out, row.tips_paid_out),
        bonus: raw_bonus.nil? || raw_bonus.to_s.strip.empty? ? nil : strict_nonnegative_decimal(raw_bonus, :bonus),
        payroll_components: Array(payload["payroll_components"]),
        loan_deduction: decimal_override(override, :loan_deduction, row.loan_deduction)
      }
    end

    def effective_settings
      @effective_settings ||= PayrollIntake::EffectiveSettings.for(
        company: company,
        pay_period: pay_period,
        source_type: session.source_type
      )
    end

    def resolved_overtime_mode
      session.evidence_snapshot.to_h.dig("intake_settings", "overtime_mode").presence ||
        session.evidence_snapshot.to_h["overtime_mode"].presence ||
        effective_settings.overtime_mode
    end

    def validated_values_for(row, override)
      values = values_for(row, override)
      mode = resolved_overtime_mode

      if mode == "source_reports"
        combined = values.fetch(:regular_hours) + values.fetch(:overtime_hours)
        weekly_combined = values.fetch(:week1_hours) + values.fetch(:week2_hours)
        if weekly_combined.positive? && !reconciles?(weekly_combined, combined)
          raise ArgumentError,
                "Week 1 + Week 2 hours (#{format('%.2f', weekly_combined)}) must reconcile with " \
                "Regular + Overtime hours (#{format('%.2f', combined)}) when overtime mode is source_reports"
        end
        if row.total_hours.to_d.positive? && !override.key?(:regular_hours) && !override.key?(:overtime_hours) && !reconciles?(combined, row.total_hours)
          raise ArgumentError, "Regular + overtime hours must equal the extracted row total of #{format('%.2f', row.total_hours)} hours"
        end
        return values
      end

      week1 = values.fetch(:week1_hours)
      week2 = values.fetch(:week2_hours)
      has_weekly = week1.positive? || week2.positive?

      if mode == "total_as_regular_warn_over_80" && !has_weekly
        combined = values.fetch(:regular_hours) + values.fetch(:overtime_hours)
        unless reconciles?(combined, row.total_hours)
          raise ArgumentError, "Regular + overtime hours must equal the extracted row total of #{format('%.2f', row.total_hours)} hours"
        end
        if values.fetch(:overtime_hours) < BigDecimal(row.overtime_hours.to_s)
          raise ArgumentError,
                "Overtime hours cannot be reduced below #{format('%.2f', row.overtime_hours)} hours in warn-over-80 mode"
        end
        return values
      end

      daily_entries = Array(row.source_payload.to_h["daily_hours"] || row.source_payload.to_h["days"]).select { |entry| entry.is_a?(Hash) }
      if mode == "daily_records" && daily_entries.any?
        regular_hours, overtime_hours, daily_errors = PayrollIntake::Adapters::SpikeEmail.split_for_daily_records(
          daily_entries,
          pay_period: pay_period
        )
        raise ArgumentError, daily_errors.first.fetch(:message) if daily_errors.any?

        unless reconciles?(regular_hours + overtime_hours, row.total_hours)
          raise ArgumentError, "Daily hours must equal the extracted row total of #{format('%.2f', row.total_hours)} hours"
        end
        unless reconciles?(values.fetch(:regular_hours), regular_hours) && reconciles?(values.fetch(:overtime_hours), overtime_hours)
          raise ArgumentError,
                "Regular/overtime overrides must match Payroll's legal daily-workweek calculation " \
                "(#{format('%.2f', regular_hours)} regular / #{format('%.2f', overtime_hours)} overtime)"
        end
        return values.merge(regular_hours: regular_hours, overtime_hours: overtime_hours)
      end

      if resolved_pay_frequency == "weekly"
        if week2.positive?
          raise ArgumentError, "Week 2 hours cannot be nonzero on a weekly pay period"
        end
        if week1 > 168
          raise ArgumentError, "Week 1 hours cannot exceed 168 hours"
        end
        unless reconciles?(week1, row.total_hours)
          raise ArgumentError, "Week 1 hours must equal the extracted row total of #{format('%.2f', row.total_hours)} hours"
        end
        regular_hours, overtime_hours = PayrollIntake::Adapters::CornerstoneWorkbook.split_for_weekly_hours(week1, 0.to_d)
      else
        weekly_total = week1 + week2
        if week1 > 168 || week2 > 168
          raise ArgumentError, "Week 1 and Week 2 hours cannot exceed 168 hours"
        end
        unless reconciles?(weekly_total, row.total_hours)
          raise ArgumentError, "Week 1 + Week 2 hours must equal the extracted row total of #{format('%.2f', row.total_hours)} hours"
        end
        regular_hours, overtime_hours = PayrollIntake::Adapters::CornerstoneWorkbook.split_for_weekly_hours(week1, week2)
      end
      unless reconciles?(values.fetch(:regular_hours), regular_hours) && reconciles?(values.fetch(:overtime_hours), overtime_hours)
        raise ArgumentError,
              "Regular/overtime overrides must match Payroll's legal weekly calculation " \
              "(#{format('%.2f', regular_hours)} regular / #{format('%.2f', overtime_hours)} overtime)"
      end

      values.merge(regular_hours: regular_hours, overtime_hours: overtime_hours)
    end

    def unresolved_validation_errors(row, override, employee)
      Array(row.errors_payload).filter_map do |payload|
        error = payload.respond_to?(:with_indifferent_access) ? payload.with_indifferent_access : {}
        code = error[:code].to_s
        next if code == "unmatched_employee" && employee.present?
        # Duplicate employee mappings across included rows are already enforced
        # by duplicate_employee_ids_for, so excluding duplicate rows resolves this.
        next if code == "duplicate_employee_id"
        next if code.in?(%w[weekly_hours_required incomplete_weekly_hours]) && repaired_weekly_hours?(row, override)

        error[:message].presence || "Resolve the stored payroll intake validation error before applying."
      end
    end

    def repaired_weekly_hours?(row, override)
      if resolved_pay_frequency == "weekly"
        return false unless override.key?(:week1_hours)

        week1 = decimal_override(override, :week1_hours, row.week1_hours)
        week2 = decimal_override(override, :week2_hours, row.week2_hours)
        return week2.zero? && reconciles?(week1, row.total_hours)
      end

      return false unless override.key?(:week1_hours) && override.key?(:week2_hours)

      week1 = decimal_override(override, :week1_hours, row.week1_hours)
      week2 = decimal_override(override, :week2_hours, row.week2_hours)
      reconciles?(week1 + week2, row.total_hours)
    end

    HOURS_KEYS = %i[regular_hours overtime_hours week1_hours week2_hours pto_hours holiday_hours].freeze

    # The worksheet's hours rules, for one intake row about to be written
    # (PayrollHoursLimit): hours no paycheck in the period could hold are
    # refused, naming the person; high but possible hours typed over the row
    # need staff to confirm exactly those hours. Hours from the file that no
    # one changed are never asked about, and hours no higher than the
    # paycheck already has are left alone.
    def hours_limit_error(row, override, employee, payroll_item, values)
      hours = { "hours_worked" => values[:regular_hours], "overtime_hours" => values[:overtime_hours],
                "holiday_hours" => values[:holiday_hours], "pto_hours" => values[:pto_hours] }
      already = payroll_item.persisted? ? PayrollHoursLimit.hours_of(payroll_item) : nil
      base = { row_id: row.id, employee_id: employee.id, source_employee_name: row.source_employee_name, name: employee.full_name }
      if (message = PayrollHoursLimit.message(hours, already, pay_period.start_date, pay_period.end_date))
        return base.merge(error: "#{employee.full_name}: #{message}", code: "too_many_hours")
      end
      return nil unless typed_over?(row, override)

      question = PayrollHoursLimit.question(hours, already, pay_period.start_date, pay_period.end_date)
      # The confirmation must name the hours that will be paid: what was typed,
      # the file's hours for anything left out, rounded to the hundredth.
      paid = { "regular" => values[:regular_hours], "overtime" => values[:overtime_hours], "holiday" => values[:holiday_hours] }
      return nil if question.nil? || PayrollHoursLimit.confirmed?(@high_hours_confirmations[row.id.to_s], paid)

      base.merge(error: "#{employee.full_name}: #{question} Confirm these hours to apply them.", code: "high_hours", question: question,
        hours: paid.transform_values { |value| PayrollHoursLimit.number(value).round(2).to_s("F") })
    end

    # A reviewed import refuses hours no paycheck in the period could hold,
    # naming each person, once its rows are written (and rolled back with
    # them). Hours no higher than the paycheck had before are left alone.
    def refuse_impossible_hours!(results, hours_before)
      return if results[:errors].any?

      ids = results[:success].map { |row| row[:employee_id].to_i }.uniq
      pay_period.payroll_items.where(employee_id: ids).includes(:employee).find_each do |item|
        message = PayrollHoursLimit.message(PayrollHoursLimit.hours_of(item), hours_before[item.employee_id],
          pay_period.start_date, pay_period.end_date)
        next unless message

        name = item.employee.full_name
        results[:errors] << { employee_id: item.employee_id, name: name, error: "#{name}: #{message}", code: "too_many_hours" }
      end
    end

    # What staff approved is never recorded as applied unless the saved
    # paychecks have exactly that: each hour at its job and rate, and none left
    # where they were taken off. Anything else, such as somebody this import
    # skipped, stops it, so staff fix that or decline the change.
    def refuse_missing_paid_leave!(client_changes, results)
      decided = client_changes&.decided_paid_leave
      return if results[:errors].any? || decided.blank?

      items = pay_period.payroll_items.where(employee_id: decided.keys).index_by(&:employee_id)
      Employee.where(id: decided.keys, company_id: company.id).find_each do |employee|
        item = items[employee.id]
        entries = decided[employee.id]
        next if entries.any? ? PayrollIntake::ClientPaidLeave.paid?(item, entries.sole) : PayrollIntake::ClientPaidLeave.on(item).nil?

        if entries.empty?
          results[:errors] << { employee_id: employee.id, name: employee.full_name, code: "paid_leave_not_removed",
            error: "#{employee.full_name}’s earlier paid time off can’t be taken off in this import. #{PayrollIntake::ClientPaidLeave::CLEAR}" }
          next
        end

        skipped = results[:skipped].find { |row| row[:employee_id].to_i == employee.id }
        results[:errors] << { employee_id: employee.id, name: employee.full_name, code: "paid_leave_not_applied",
          error: [ "#{employee.full_name}’s paid time off can’t be added in this import.", skipped&.dig(:reason),
            "Fix that and import again, or choose “Don’t apply this change” and say why." ].compact.join(" ") }
      end
    end

    def confirm_reviewed_extra_hours!(client_changes, results, hours_before, confirm_hours_for)
      extra_hours_ids = Array(client_changes&.review_decisions)
        .filter_map { |row| row[:employee_id].to_i if row[:kind] == "extra_hours" && row[:decision] == "apply" }
      paid_ids = results[:success].map { |row| row[:employee_id].to_i }

      pay_period.payroll_items.where(employee_id: extra_hours_ids & paid_ids).includes(:employee).find_each do |item|
        PayrollHoursLimit.require_confirmation!(PayrollHoursLimit.hours_of(item), hours_before[item.employee_id],
          period: pay_period, employee: item.employee, confirmation: confirm_hours_for&.call(item.employee_id),
          wage_rates: item.wage_rate_hours)
      end
    end

    # Staff typed hours over this row: an hours box no longer matches the file.
    def typed_over?(row, override)
      from_file = values_for(row, {})
      typed = values_for(row, override)
      HOURS_KEYS.any? { |key| typed[key] != from_file[key] }
    rescue ArgumentError
      true
    end

    def decimal_override(override, key, fallback)
      value = override.key?(key) ? override[key] : fallback
      strict_nonnegative_decimal(value, key)
    end

    def strict_nonnegative_decimal(value, key)
      raise ArgumentError, "#{key.to_s.humanize} must be a finite non-negative number" if value == true || value == false

      number = BigDecimal(value.to_s, exception: false)
      raise ArgumentError, "#{key.to_s.humanize} must be a finite non-negative number" unless number&.finite? && !number.negative?

      number.round(2)
    end

    def reconciles?(left, right)
      (BigDecimal(left.to_s) - BigDecimal(right.to_s)).abs <= BigDecimal("0.01")
    end

    # pto_hours: the file's own, which staff confirm before it replaces theirs.
    def overwrite_error_for(payroll_item, pto_hours: 0)
      return nil if overwrite_confirmed?(payroll_item)

      if PayrollIntake::ClientPaidLeave.replaces_staff?(payroll_item, pto_hours)
        saved, file = [ PayrollIntake::ClientPaidLeave.total(payroll_item), pto_hours ].map { |hours| ExtraHoursPolicy.format_hours(hours) }
        return "Staff entered #{saved} hours of paid time off for #{payroll_item.employee.full_name} and the file has #{file}. " \
          "To use the file’s, confirm replacing the saved entries. To keep #{saved}, take the paid time off out of the file."
      end
      return nil unless self.class.replaces_other_source?(payroll_item, session.source_type)

      "Payroll item already exists from another source or manual entry. Use force overwrite only after review."
    end

    def reviewed_replace?(payroll_item)
      overwrite_employee_ids.present? && overwrite_confirmed?(payroll_item) &&
        self.class.replaces_other_source?(payroll_item, session.source_type)
    end

    def overwrite_confirmed?(payroll_item)
      force_overwrite && (overwrite_employee_ids.nil? || overwrite_employee_ids.include?(payroll_item.employee_id))
    end

    def update_pay_period_after_apply!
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
    end

    def apply_values!(payroll_item, employee, values, matched_row: nil, held_leave: nil)
      # Staff's hours stay, unless they agreed to different ones from the file.
      staff_leave = held_leave if held_leave&.dig("owner") == "staff" && values[:pto_hours].in?([ 0, held_leave["hours"] ])
      prepare_payroll_item_for_intake!(payroll_item, employee)

      payroll_item.hours_worked = values[:regular_hours]
      payroll_item.overtime_hours = values[:overtime_hours]
      payroll_item.pto_hours = staff_leave ? 0 : values[:pto_hours]
      payroll_item.holiday_hours = values[:holiday_hours]
      payroll_item.reported_tips = values[:reported_tips]
      payroll_item.tips_paid_out = values[:tips_paid_out]
      payroll_item.tips = 0.to_d if payroll_item.respond_to?(:tips=)
      persist_tip_components!(payroll_item, values)
      payroll_item.loan_deduction = values[:loan_deduction]
      PayrollBonusInput.import!(payroll_item, values[:bonus], source: "import") unless values[:bonus].nil?
      payroll_item.import_source = session.source_type
      payroll_item.import_origin = "intake"
      record_reviewed_hours_baseline!(payroll_item, values) if payroll_item.tracks_reviewed_hours?
      payroll_item.sync_default_payroll_adjustments!(employee)
      if universal_workbook? || values[:payroll_components].any?
        PayrollIntake::ComponentApplier.new(pay_period: pay_period).apply!(payroll_item, values[:payroll_components])
      end
      apply_reviewed_client_changes!(payroll_item, employee, matched_row) if matched_row.present?
      staff_leave ? PayrollIntake::ClientPaidLeave.put_back!(payroll_item, staff_leave) : PayrollIntake::ClientPaidLeave.record_file!(payroll_item)
      apply_client_paid_leave!(payroll_item, matched_row, held_leave)
      payroll_item.calculate!
    end

    # The client's approved paid time off goes on last. A file applied without
    # a client review keeps what an earlier review approved.
    def apply_client_paid_leave!(payroll_item, matched_row, held_leave)
      if matched_row&.key?(:client_paid_leave)
        PayrollIntake::ClientPaidLeave.put_on!(payroll_item, entries: matched_row[:client_paid_leave],
          **matched_row.fetch(:client_paid_leave_submission, { submission_id: nil, revision: nil }))
      elsif held_leave&.dig("owner") == "client"
        PayrollIntake::ClientPaidLeave.put_back!(payroll_item, held_leave)
      end
    end

    def record_reviewed_hours_baseline!(payroll_item, values)
      data = payroll_item.custom_columns_data.is_a?(Hash) ? payroll_item.custom_columns_data.deep_dup : {}
      recorded_hours = {
        "regular_hours" => BigDecimal(values[:regular_hours].to_s).to_s("F"),
        "overtime_hours" => BigDecimal(values[:overtime_hours].to_s).to_s("F")
      }
      data["imported_hours"] = recorded_hours
      data["mosa_imported_hours"] = recorded_hours
      payroll_item.custom_columns_data = data
    end

    def persist_tip_components!(payroll_item, values)
      components = [
        { "label" => "Tips 1", "amount" => values[:week1_tips].to_d.round(2).to_f },
        { "label" => "Tips 2", "amount" => values[:week2_tips].to_d.round(2).to_f }
      ].select { |component| component["amount"].positive? }

      data = payroll_item.custom_columns_data.is_a?(Hash) ? payroll_item.custom_columns_data.deep_dup : {}
      if components.any?
        data["tip_components"] = components
      else
        data.delete("tip_components")
        data.delete(:tip_components)
      end
      payroll_item.custom_columns_data = data
    end

    def prepare_payroll_item_for_intake!(payroll_item, employee)
      if payroll_item.new_record?
        payroll_item.company_id = company.id
      else
        reset_stale_intake_item_fields!(payroll_item, employee)
      end

      payroll_item.additional_withholding = employee.additional_withholding.to_f
      payroll_item.clear_wage_rate_hours!
      payroll_item.employment_type = employee.payroll_compensation_on(@pay_period.end_date).employment_type
      payroll_item.pay_rate = employee.default_payroll_rate_on(pay_period.end_date)
    end

    def reset_stale_intake_item_fields!(payroll_item, employee)
      salary_override = salary_override_to_preserve(payroll_item, employee)

      payroll_item.additional_withholding = employee.additional_withholding.to_f
      payroll_item.additional_withholding_override = nil
      payroll_item.withholding_tax_adjustment = nil
      payroll_item.withholding_tax_override = nil
      payroll_item.salary_override = salary_override
      payroll_item.holiday_hours = 0
      payroll_item.pto_hours = 0
      unless universal_workbook? && PayrollBonusInput.manual?(payroll_item)
        payroll_item.bonus = 0
        # A blank replacement clears source-controlled bonus provenance so
        # stale "import" metadata never remains on a zeroed bonus. Manual
        # bonuses preserve both their amount and bonus_source = "manual".
        payroll_item.bonus_source = nil
        payroll_item.imported_bonus = nil
      end
      payroll_item.non_taxable_pay = 0
      payroll_item.loan_payment = 0
      payroll_item.insurance_payment = 0
      payroll_item.custom_earnings = []
      payroll_item.custom_deductions = []
      payroll_item.payroll_adjustments = [] unless payroll_item.payroll_adjustments_overridden?
      if universal_workbook?
        import_entries = payroll_item.payroll_item_field_entries.select { |entry| entry.source == "import" }
        payroll_item.payroll_item_field_entries.destroy(*import_entries)
      else
        payroll_item.payroll_item_field_entries.destroy_all
      end
      payroll_item.custom_columns_data = reset_intake_custom_columns(payroll_item.custom_columns_data)
    end

    def salary_override_to_preserve(payroll_item, employee)
      return payroll_item.salary_override if employee.payroll_compensation_on(@pay_period.end_date).variable_salary?

      nil
    end

    def validate_contractor_fields!(employee, values)
      compensation = employee.payroll_compensation_on(pay_period.end_date)
      return unless compensation.employment_type == "contractor"

      errors = []
      if values.fetch(:pto_hours).positive?
        errors << "1099 contractors cannot receive PTO hours (#{format('%.2f', values[:pto_hours])}). Clear PTO Hours before applying."
      end
      if values.fetch(:holiday_hours).positive?
        errors << "1099 contractors cannot receive holiday hours (#{format('%.2f', values[:holiday_hours])}). Clear Holiday Hours before applying."
      end
      if values.fetch(:reported_tips).positive? || values.fetch(:tips_paid_out).positive?
        errors << "1099 contractors cannot receive employee tips or tip offsets. Clear Tips before applying."
      end
      if compensation.contractor_pay_type != "hourly" &&
        (values.fetch(:regular_hours).positive? || values.fetch(:overtime_hours).positive? ||
          values.fetch(:week1_hours).positive? || values.fetch(:week2_hours).positive?)
        errors << "Flat-fee 1099 contractors cannot receive hourly wages via hours columns. Clear Hours before applying."
      end
      raise ArgumentError, errors.join(" ") if errors.any?
    end

    def apply_universal_workbook_reviewed_decisions!(matched_data:, disposition_plan:, unpaid_owners:, tips_paid_out_from_tips:, results:)
      excluded_employee_ids = pay_period.pay_period_excluded_employees.pluck(:employee_id).to_set
      decisions = disposition_plan.decisions
      duplicate_employee_ids = duplicate_employee_ids_for(decisions, excluded_employee_ids)
      matched_rows = Array(matched_data).map { |entry| entry.to_h.deep_symbolize_keys }
      matched_by_employee_id = matched_rows.index_by { |entry| entry[:employee_id].to_i }
      handled_employee_ids = Set.new
      kept_hours_leave = []

      decisions.each do |decision|
        row = decision.row
        override = decision.override
        if decision.included? && unpaid_owners.key?(row.employee_id)
          decision.disposition = "excluded"
          decision.reason = unpaid_owners[row.employee_id]
        end

        unless decision.included?
          disposition_plan.apply!(decision, status: "skipped")
          results[:skipped] << {
            employee_id: row.employee_id,
            name: row.source_employee_name,
            reason: decision.reason || decision.disposition
          }
          next
        end

        if row.warnings_payload.any? && !acknowledged?(override)
          results[:errors] << { employee_id: row.employee_id, name: row.source_employee_name, error: "Review or acknowledge row warnings before applying." }
          next
        end

        employee = employee_for(row, override)
        unless employee
          results[:errors] << { employee_id: row.employee_id, name: row.source_employee_name, error: "Employee mapping required" }
          next
        end

        if excluded_employee_ids.include?(employee.id)
          results[:errors] << { employee_id: employee.id, name: row.source_employee_name, error: "This employee is excluded from the pay period. Choose Excluded and record why." }
          next
        end

        if duplicate_employee_ids.include?(employee.id)
          results[:errors] << { employee_id: employee.id, name: row.source_employee_name, error: "Multiple included intake rows map to #{employee.full_name}. Exclude duplicates before applying." }
          next
        end

        existing_item = pay_period.payroll_items.find_by(employee_id: employee.id)
        if (readiness_blocker = PayrollReadinessPolicy.readiness_blocker_for(pay_period: pay_period, employee: employee, payroll_item: existing_item))
          handled_employee_ids << employee.id
          disposition_plan.apply!(decision, status: "skipped")
          results[:skipped] << {
            row_id: row.id,
            employee_id: employee.id,
            name: employee.full_name,
            source_employee_name: row.source_employee_name,
            reason: "Skipped — #{readiness_blocker.reason} Hours were not imported.",
            code: "employee_readiness_incomplete",
            missing_keys: readiness_blocker.missing_keys
          }
          next
        end

        unresolved_errors = unresolved_validation_errors(row, override, employee)
        if unresolved_errors.any?
          results[:errors] << { employee_id: employee.id, name: row.source_employee_name, error: unresolved_errors.join(" ") }
          next
        end

        matched_row = matched_by_employee_id[employee.id]
        handled_employee_ids << employee.id

        values = validated_values_for(row, override)
        if values[:tips_paid_out].positive? && values[:reported_tips] < values[:tips_paid_out]
          values[:reported_tips] = values[:tips_paid_out]
        end
        validate_contractor_fields!(employee, values)

        payroll_item = pay_period.payroll_items.lock.find_or_initialize_by(employee_id: employee.id)
        overwrite_error = overwrite_error_for(payroll_item, pto_hours: values[:pto_hours])
        if overwrite_error
          results[:errors] << { employee_id: employee.id, name: row.source_employee_name, error: overwrite_error }
          next
        end

        if payroll_item.variable_salary_missing? && matched_row&.dig(:period_pay).to_d <= 0
          results[:errors] << { employee_id: employee.id, name: row.source_employee_name, error: "Enter this employee's variable salary amount before applying payroll intake." }
          next
        end

        held_leave = PayrollIntake::ClientPaidLeave.hold!(payroll_item)
        unless @hours_write.accept?(payroll_item, source: session.source_type,
            reviewed_replace: reviewed_replace?(payroll_item))
          disposition_plan.apply!(decision, status: "skipped")
          results[:skipped] << { row_id: row.id, employee_id: employee.id, name: employee.full_name,
            reason: HoursSources::Write::KEPT_SAVED_HOURS }
          # Keeping the worked hours says nothing about the paid time off
          # staff approved or took off in the same review.
          if matched_row&.key?(:client_paid_leave)
            kept_hours_leave << matched_row.slice(:employee_id, :client_paid_leave, :client_paid_leave_submission).merge(client_paid_leave_only: true)
          else
            PayrollIntake::ClientPaidLeave.keep_for_staff!(payroll_item)
          end
          next
        end

        # As in #call: release an approved run only for a row about to be built.
        PayrollFrozenLines.release!(pay_period, reason: "A reviewed payroll import was applied after approval.")
        apply_values!(payroll_item, employee, values, matched_row: matched_row, held_leave: held_leave)
        row.update!(
          employee: employee,
          applied_payroll_item: payroll_item,
          status: "applied",
          excluded: false,
          staff_overrides: override,
          week1_hours: values[:week1_hours],
          week2_hours: values[:week2_hours],
          regular_hours: values[:regular_hours],
          overtime_hours: values[:overtime_hours],
          week1_tips: values[:week1_tips],
          week2_tips: values[:week2_tips],
          reported_tips: values[:reported_tips],
          tips_paid_out: values[:tips_paid_out],
          loan_deduction: values[:loan_deduction],
          validation_errors: []
        )
        disposition_plan.apply!(
          decision,
          status: "applied",
          employee: employee,
          payroll_item: payroll_item,
          staff_overrides: override
        )

        results[:success] << {
          employee_id: employee.id,
          employee_name: employee.full_name,
          regular_hours: payroll_item.hours_worked.to_f,
          overtime_hours: payroll_item.overtime_hours.to_f,
          pto_hours: payroll_item.pto_hours.to_f,
          holiday_hours: payroll_item.holiday_hours.to_f,
          reported_tips: payroll_item.reported_tips.to_f,
          tips_paid_out: payroll_item.tips_paid_out.to_f,
          bonus: payroll_item.bonus.to_f,
          loan_deduction: payroll_item.loan_deduction.to_f
        }
      rescue ActiveRecord::RecordInvalid, ArgumentError => e
        results[:errors] << { employee_id: row.employee_id, name: row.source_employee_name, error: e.message }
      end

      return if results[:errors].any?

      client_only_rows = matched_rows.reject { |entry| handled_employee_ids.include?(entry[:employee_id].to_i) } + kept_hours_leave
      return if client_only_rows.empty?

      # ImportService exempts reviewed-hours rows from its replace check, so a
      # client change must not replace one another source saved unless staff
      # confirmed that person, the same rule source rows follow above.
      client_only_rows.each do |entry|
        next if entry[:restore_client_hours_only] || entry[:client_paid_leave_only]

        item = pay_period.payroll_items.find_by(employee_id: entry[:employee_id])
        next unless item&.tracks_reviewed_hours? && (overwrite_error = overwrite_error_for(item))

        results[:errors] << { employee_id: item.employee_id, name: item.employee.full_name, error: overwrite_error }
      end
      return if results[:errors].any?

      extra_results = PayrollImport::ImportService.new(pay_period, actor: actor, hours_write: @hours_write, source: session.source_type).apply!(
        matched: client_only_rows,
        force_overwrite: force_overwrite,
        tips_paid_out_from_tips: tips_paid_out_from_tips,
        overwrite_employee_ids: overwrite_employee_ids&.to_a
      )
      results[:success].concat(Array(extra_results[:success]))
      results[:skipped].concat(Array(extra_results[:skipped]))
      results[:errors].concat(Array(extra_results[:errors]))
    end

    def apply_reviewed_client_changes!(payroll_item, employee, matched_row)
      applier = PayrollIntake::ClientChangeApplier.new(pay_period: pay_period)
      applier.apply_period_pay!(payroll_item, employee, matched_row)
      if matched_row[:client_extra_hours].present?
        applier.apply_client_hours!(payroll_item, employee, matched_row, use_selected_wage_rate_for_existing: true)
      end
      applier.sync_client_change_evidence!(payroll_item, matched_row)
    end

    def reset_intake_custom_columns(custom_columns_data)
      data = custom_columns_data.is_a?(Hash) ? custom_columns_data.deep_dup : {}
      data.except(
        "wage_rate_hours",
        :wage_rate_hours,
        "client_change_evidence",
        :client_change_evidence
      )
    end
  end
end
