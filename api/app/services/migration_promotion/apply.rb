# frozen_string_literal: true

module MigrationPromotion
  class Apply
    ACKNOWLEDGEMENT = "APPLY REHEARSAL TO LIVE CLIENT"
    PAYMENT_DISPOSITIONS = PayPeriod::PROMOTION_PAYMENT_DISPOSITIONS.freeze
    PAYROLL_ITEM_CLEAR_COLUMNS = {
      "check_number" => nil,
      "check_date" => nil,
      "check_printed_at" => nil,
      "check_print_count" => 0,
      "check_prepared_at" => nil,
      "check_prepared_source_updated_at" => nil,
      "reprint_of_check_number" => nil,
      "replaced_check_number" => nil,
      "voided" => false,
      "voided_at" => nil,
      "voided_by_user_id" => nil,
      "void_reason" => nil,
      "correction_for_payroll_item_id" => nil,
      "correction_reason" => nil
    }.freeze

    def initialize(rehearsal:, actor:, acknowledgement:, payment_dispositions:, replace_contact_employee_ids: [],
      storage: nil)
      @rehearsal = rehearsal
      @target_company = rehearsal.migration_source_company
      @actor = actor
      @acknowledgement = acknowledgement
      @payment_dispositions = payment_dispositions.to_h.stringify_keys
      @replace_contact_employee_ids = Array(replace_contact_employee_ids)
      @storage = storage
    end

    def call
      uploaded_keys = []
      authorize!
      raise ArgumentError, "Confirm application of the rehearsal to the live client" unless acknowledgement == ACKNOWLEDGEMENT

      promoted_periods = []
      transaction_options = ApplicationRecord.connection.transaction_open? ? {} : { isolation: :repeatable_read }
      ApplicationRecord.transaction(**transaction_options) do
        lock_companies!
        preview = Preview.new(rehearsal: rehearsal)
        payload = preview.call
        raise ArgumentError, payload.fetch(:blockers).join("; ") unless payload.fetch(:ready_to_apply)
        validate_payment_dispositions!(preview.source_periods)

        backup = preview.promotion_backup
        mapping = preview.employee_mapping
        target_company.pay_periods.draft.find_each(&:destroy!)
        maps = SetupSynchronizer.new(
          rehearsal: rehearsal,
          target_company: target_company,
          actor: actor,
          mapping: mapping,
          replace_contact_employee_ids: replace_contact_employee_ids,
          w4_governs_from: preview.source_periods.map(&:pay_date).min,
          w4_pay_dates: preview.source_periods.map(&:pay_date),
          storage: storage,
          uploaded_keys: uploaded_keys
        ).call
        promoted_periods = preview.source_periods.map do |source|
          copy_period!(source, maps, payment_disposition: payment_disposition_for(source))
        end
        apply_financial_effects!(promoted_periods.select(&:committed?))
        verify!(preview.source_periods, promoted_periods)

        completed_at = Time.current
        rehearsal.update!(
          test_workspace_sealed_at: completed_at,
          test_workspace_manifest: rehearsal.test_workspace_manifest.merge(
            "promotion_status" => "completed",
            "promotion_backup_company_id" => backup.id,
            "promoted_target_company_id" => target_company.id,
            "promoted_source_pay_period_ids" => preview.source_periods.map(&:id),
            "promoted_pay_period_ids" => promoted_periods.map(&:id),
            "promoted_payment_dispositions" => payment_disposition_manifest(promoted_periods),
            "promoted_at" => completed_at.iso8601
          )
        )
        target_company.touch
        audit_completed!(backup, preview.source_periods, promoted_periods, maps)
      end

      promoted_periods
    rescue StandardError
      if uploaded_keys.any? && target_company
        W4EvidencePromoter.cleanup_uncommitted_uploads!(
          company_id: target_company.id,
          keys: uploaded_keys,
          storage: storage
        )
      end
      raise
    end

    private

    attr_reader :rehearsal, :target_company, :actor, :acknowledgement, :payment_dispositions,
      :replace_contact_employee_ids, :storage

    def authorize!
      allowed = actor&.organization_admin? && actor.can_access_company?(rehearsal.id) &&
        actor.can_access_company?(target_company&.id) && StaffRolePolicy.allowed?(actor, :manage_organization)
      raise ArgumentError, "An organization administrator with access to both clients is required" unless allowed
    end

    def lock_companies!
      Company.lock.where(id: [ rehearsal.id, target_company.id ]).order(:id).load
      rehearsal.reload
      target_company.reload
    end

    def validate_payment_dispositions!(source_periods)
      expected_ids = source_periods.map { |period| period.id.to_s }.sort
      submitted_ids = payment_dispositions.keys.sort
      unless submitted_ids == expected_ids
        raise ArgumentError, "Choose whether each rehearsal payroll was already paid or should be processed in Cornerstone"
      end

      invalid = payment_dispositions.values - PAYMENT_DISPOSITIONS
      return if invalid.empty?

      raise ArgumentError, "Payment disposition is invalid"
    end

    def payment_disposition_for(source)
      payment_dispositions.fetch(source.id.to_s)
    end

    def copy_period!(source, maps, payment_disposition:)
      attributes = source.attributes.except(
        "id", "created_at", "updated_at", "company_id", "company_pay_schedule_id", "company_workweek_id",
        "corrects_pay_period_id", "source_pay_period_id", "superseded_by_id", "intake_stale_session_id",
        "test_workspace_source_pay_period_id", "test_workspace_role", "promotion_source_pay_period_id"
      )
      record_only = payment_disposition == "record_only"
      target = PayPeriod.create!(attributes.merge(
        company: target_company,
        company_pay_schedule: source.company_pay_schedule_id && maps.fetch(:pay_schedules).fetch(source.company_pay_schedule_id),
        company_workweek: source.company_workweek_id && maps.fetch(:workweeks).fetch(source.company_workweek_id),
        rollback_review_required: false,
        status: record_only ? "committed" : "calculated",
        parallel_run: false,
        run_purpose_source: "production_migration",
        cycle: "regular",
        promotion_source_pay_period: source,
        promotion_payment_disposition: payment_disposition,
        created_by_id: actor.id,
        calculated_by_id: actor.id,
        calculated_at: source.calculated_at || Time.current,
        approved_by_id: nil,
        approved_at: nil,
        committed_by_id: record_only ? actor.id : nil,
        committed_at: record_only ? Time.current : nil,
        correction_status: nil,
        corrects_pay_period_id: nil,
        source_pay_period_id: nil,
        superseded_by_id: nil,
        # Promotion itself never starts tax sync. Record-only payrolls remain
        # historical; unpaid payrolls enter the normal live approval workflow.
        tax_sync_status: nil,
        tax_sync_attempts: 0,
        tax_sync_last_error: nil,
        tax_synced_at: nil,
        tax_sync_idempotency_key: nil,
        intake_stale_at: nil,
        intake_stale_reason: nil,
        intake_stale_session_id: nil
      ))

      source.payroll_items.financially_reportable.includes(:employee).order(:id).each do |source_item|
        target_employee = maps.fetch(:employees).fetch(source_item.employee_id)
        target_item = copy_record!(
          source_item,
          PAYROLL_ITEM_CLEAR_COLUMNS.merge(
            company: target_company,
            pay_period: target,
            employee: target_employee,
            # Committed payroll must retain the choice that applied when the
            # rehearsal was calculated. A nil committed value means paper
            # check, even when the employee is configured for direct deposit.
            payment_delivery_method: source_item.effective_payment_delivery_method,
            custom_columns_data: promoted_custom_columns_data(source_item, maps),
            tax_rule_snapshot: promoted_tax_rule_snapshot(source_item, maps),
            calculation_context_snapshot: promoted_calculation_context_snapshot(
              source_item,
              source_period: source,
              target_period: target,
              target_employee: target_employee
            )
          )
        )
        source_item.payroll_item_earnings.order(:id).each do |earning|
          copy_record!(earning, payroll_item: target_item)
        end
        source_item.payroll_item_deductions.order(:id).each do |deduction|
          copy_record!(
            deduction,
            payroll_item: target_item,
            deduction_type: maps.fetch(:deduction_types).fetch(deduction.deduction_type_id),
            employee_loan: deduction.employee_loan_id && maps.fetch(:loans).fetch(deduction.employee_loan_id)
          )
        end
        source_item.payroll_item_field_entries.order(:id).each do |entry|
          copy_record!(
            entry,
            payroll_item: target_item,
            payroll_field_definition: entry.payroll_field_definition_id &&
              maps.fetch(:payroll_field_definitions).fetch(entry.payroll_field_definition_id)
          )
        end
      end
      source.pay_period_excluded_employees.order(:id).each do |excluded|
        copy_record!(excluded, pay_period: target, employee: maps.fetch(:employees).fetch(excluded.employee_id))
      end
      target
    end

    # The recorded W-4 election and/or derived withholding-letter floor are
    # remapped to the clean client's copies so stale-election checks compare
    # like with like.
    def promoted_tax_rule_snapshot(source_item, maps)
      snapshot = source_item.tax_rule_snapshot.deep_dup
      w4 = snapshot["w4"]
      return snapshot unless w4.is_a?(Hash)

      updated_w4 = w4.dup
      if updated_w4["election_id"].present?
        copy = maps.fetch(:w4_elections)[updated_w4["election_id"]]
        raise ArgumentError, "Rehearsal payroll records a W-4 election that wasn't copied" unless copy

        updated_w4["election_id"] = copy.id
      end
      if updated_w4["withholding_letter_id"].present?
        letter_copy = maps.fetch(:w4_withholding_letters)[updated_w4["withholding_letter_id"]]
        raise ArgumentError, "Rehearsal payroll records a withholding letter that wasn't copied" unless letter_copy

        updated_w4["withholding_letter_id"] = letter_copy.id
      end

      snapshot.merge("w4" => updated_w4)
    end

    # Translate a paycheck_input_fingerprint ONLY when the rehearsal item was
    # still current against the rehearsal employee's inputs AND the promoted
    # live employee's inputs are equivalent apart from remapped record IDs, so
    # stale rehearsal items and live-only input differences (e.g. retirement
    # year inputs) still require recalculation.
    def promoted_calculation_context_snapshot(source_item, source_period:, target_period:, target_employee:)
      snapshot = source_item.calculation_context_snapshot.deep_dup
      return snapshot unless snapshot.is_a?(Hash) && snapshot["paycheck_input_fingerprint"].present?

      source_current = PayrollCalculationContext.paycheck_input_fingerprint(
        employee: source_item.employee,
        pay_period: source_period
      )
      return snapshot unless snapshot["paycheck_input_fingerprint"] == source_current
      fresh_target_employee = Employee.find(target_employee.id)
      unless PayrollCalculationContext.equivalent_promoted_inputs?(
        source_employee: source_item.employee,
        source_pay_period: source_period,
        target_employee: fresh_target_employee,
        target_pay_period: target_period
      )
        return snapshot
      end

      snapshot.merge(
        "paycheck_input_fingerprint" => PayrollCalculationContext.paycheck_input_fingerprint(
          employee: fresh_target_employee,
          pay_period: target_period
        )
      )
    end

    def apply_financial_effects!(periods)
      company_ytds = {}
      employee_ytds = {}
      periods.each do |period|
        year = period.pay_date.year
        company_ytd = company_ytds[year] ||= CompanyYtdTotal.find_by(company: target_company, year: year) ||
          CompanyYtdTotal.create_or_find_by!(company: target_company, year: year)
        period.payroll_items.includes(:employee, payroll_item_deductions: :deduction_type).order(:employee_id, :id).each do |item|
          PayrollCalculator.for(item.employee, item).apply_loan_payments!
          employee_ytd = employee_ytds[[ item.employee_id, year ]] ||=
            EmployeeYtdTotal.find_by(employee: item.employee, year: year) ||
              EmployeeYtdTotal.create_or_find_by!(employee: item.employee, year: year)
          employee_ytd.add_payroll_item!(item)
          company_ytd.add_payroll_item!(item)
        end
        PayrollLiabilityPostingService.post!(pay_period: period, actor: actor)
      end
    end

    def verify!(sources, targets)
      raise "Rehearsal promotion period-count verification failed" unless sources.length == targets.length

      sources.zip(targets).each do |source, target|
        source_totals = source.payroll_items.financially_reportable.pick(
          Arel.sql("COUNT(*)"), Arel.sql("COALESCE(SUM(gross_pay), 0)"), Arel.sql("COALESCE(SUM(net_pay), 0)")
        )
        target_totals = target.payroll_items.financially_reportable.pick(
          Arel.sql("COUNT(*)"), Arel.sql("COALESCE(SUM(gross_pay), 0)"), Arel.sql("COALESCE(SUM(net_pay), 0)")
        )
        raise "Rehearsal promotion payroll-total verification failed" unless source_totals == target_totals
      end
    end

    # The floor-cut record names rehearsal loans; commit's loan guard reads it
    # against the promoted ones. A loan no longer in the rehearsal has no due
    # payment to explain, so its entry is dropped.
    def promoted_custom_columns_data(source_item, maps)
      data = source_item.custom_columns_data
      return data unless data.is_a?(Hash) && data.key?(PayrollItem::FLOOR_CAPPED_LOANS_KEY)

      loans = maps.fetch(:loans)
      capped = source_item.floor_capped_loan_payments.filter_map do |loan_id, entry|
        loan = loans[loan_id.to_i]
        [ loan.id.to_s, entry ] if loan
      end.to_h
      data = data.except(PayrollItem::FLOOR_CAPPED_LOANS_KEY)
      capped.any? ? data.merge(PayrollItem::FLOOR_CAPPED_LOANS_KEY => capped) : data
    end

    def copy_record!(source, overrides = {})
      attributes = source.attributes.except("id", "created_at", "updated_at")
      attributes.delete("company_id") if source.is_a?(CompanyFromParent)
      source.class.create!(attributes.merge(overrides.stringify_keys))
    end

    def payment_disposition_manifest(periods)
      periods.to_h { |period| [ period.id.to_s, period.promotion_payment_disposition ] }
    end

    def audit_completed!(backup, sources, targets, maps)
      AuditLog.record!(
        user: actor,
        organization_id: target_company.organization_id,
        company_id: target_company.id,
        action: "migration_promotion#completed",
        record_type: "companies",
        record_id: target_company.id,
        subject_name: target_company.name,
        metadata: {
          rehearsal_company_id: rehearsal.id,
          backup_company_id: backup.id,
          source_pay_period_ids: sources.map(&:id),
          promoted_pay_period_ids: targets.map(&:id),
          promoted_payment_dispositions: payment_disposition_manifest(targets),
          employee_count: target_company.employees.count,
          promoted_gross_pay: targets.sum { |period| period.payroll_items.sum(:gross_pay).to_d },
          promoted_net_pay: targets.sum { |period| period.payroll_items.sum(:net_pay).to_d },
          promoted_w4_signatures_count: maps.fetch(:w4_signatures, {}).size,
          promoted_w4_assisted_sessions_count: maps.fetch(:w4_assisted_sessions, {}).size,
          promoted_w4_tax_id_history_count: maps.fetch(:w4_tax_id_history_count, 0),
          promoted_w4_withholding_letters_count: maps.fetch(:w4_withholding_letters, {}).size,
          promoted_w4_change_requests_count: maps.fetch(:w4_change_requests, {}).size,
          promoted_w4_signed_form_uploads_count: maps.fetch(:w4_signed_form_uploads, {}).size
        }
      )
    end
  end
end
