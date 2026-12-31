# frozen_string_literal: true

module TimeTracking
  class ApplyImportService
    def initialize(import:, mappings:, applied_by:, acknowledge_negative_adjustments: false, negative_adjustment_note: nil, hours_write: nil,
      worksheet_expectation: nil)
      @import = import
      # Staff applying an import answer draft overlap prompts. The late-hours
      # service applies a verified batch with nobody to ask, so it confirms.
      @worksheet_expectation = worksheet_expectation
      @confirm_worksheet_overlap = hours_write.nil?
      @mappings = Array(mappings)
      @applied_by = applied_by
      # Interactive finalized imports supply a writer. The late-hours service
      # applies a verified batch to its own supplemental run without a prompt.
      @hours_write = hours_write || (HoursSources::Write.new(actor: applied_by) unless import.finalized_batch?)
      @pay_period = import.pay_period
      @company = @pay_period.company
      @source = import.time_tracking_source
      @acknowledge_negative_adjustments = ActiveModel::Type::Boolean.new.cast(acknowledge_negative_adjustments)
      @negative_adjustment_note = negative_adjustment_note.to_s.strip
    end

    def call
      acknowledgement_ids = { batch: [], entries: [] }
      results = PayPeriodWorksheetDrafts.with_lock(@pay_period, actor: @applied_by, lock: "FOR NO KEY UPDATE") do |drafts|
        @worksheet_drafts = drafts
        @worksheet_expectation = @worksheet_drafts.confirmed_expectation if @confirm_worksheet_overlap
        apply_locked!(acknowledgement_ids)
      end
      AirePayrollAcknowledgement.dispatch_pending!(ids: acknowledgement_ids[:batch]) if acknowledgement_ids[:batch].any?
      AirePayrollEntryAcknowledgement.dispatch_pending!(ids: acknowledgement_ids[:entries]) if acknowledgement_ids[:entries].any?
      results
    ensure
      @correction_coverage = nil
      @ordinary_processed_payload = nil
      @source_employees_by_id = nil
    end

    private

    def apply_locked!(acknowledgement_ids)
      # A delayed external batch or finalizer cannot apply to a period native
      # timekeeping owns (p3.16, #889). Legacy periods apply as before.
      Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: @pay_period)
      raise ArgumentError, "Cannot apply to a non-editable pay period" unless @pay_period.can_edit?
      PayrollSubmissions::Raises.refuse_import_while_waiting!(@pay_period)
      # Hold the source row through the enclosing payroll transaction so a
      # concurrent settings update cannot disable it midway through application.
      raise ArgumentError, "Time tracking source is inactive" unless @source.lock!.active?
      if finalized_batch?
        @source.connector.require!(:finalized_batch_v2)
        @source.connector.require!(:exact_line_receipts_v2)
        unless @source.historical_reconciliation_complete?
          raise ArgumentError, "Approve complete historical payroll reconciliation before applying new payroll time"
        end
      end
      results = nil

      @import.with_lock(requires_new: true) do
        raise ArgumentError, "Only previewed time tracking imports can be applied" unless @import.status == "previewed"
        @correction_coverage = CorrectionCoverage.new(@import, locked_snapshot: true)
        @ordinary_processed_payload = nil
        @source_employees_by_id = nil
        validate_preview_provenance!
        # Under the pay period lock a lock reopen also takes (LockReopen).
        if finalized_batch? && AirePayrollCalendarPeriod.superseded_batch?(source: @source, batch_id: @import.external_batch_id)
          raise ArgumentError, "This time tracking batch was replaced when its lock was reopened. Wait for the new lock and refresh."
        end
        validate_negative_adjustment_acknowledgement!

        rows = Array(ordinary_processed_payload["rows"] || ordinary_processed_payload[:rows])
        if @mappings.map { |mapping| (mapping[:source_user_id] || mapping["source_user_id"]).to_s }.uniq.size != @mappings.size
          raise ArgumentError, "Map each source employee exactly once"
        end
        mapping_by_source_id = @mappings.index_by { |m| (m[:source_user_id] || m["source_user_id"]).to_s }
        excluded_employee_ids = @pay_period.pay_period_excluded_employees.pluck(:employee_id).to_set
        current_import_source = import_source_key
        source_key = current_import_source.split(":").first(3).join(":")
        included_employee_ids = rows.filter_map do |row|
          source_user_id = row["source_user_id"].to_s
          override = mapping_by_source_id[source_user_id] || {}
          include_value = override.key?(:include) || override.key?("include") ? (override[:include] || override["include"]) : true
          next unless ActiveModel::Type::Boolean.new.cast(include_value)

          (override[:employee_id] || override["employee_id"] || row["employee_id"]).presence&.to_i
        end.uniq
        employees_by_id = Employee.active.preload(:employee_wage_rates, :employee_wage_rate_versions, :employee_compensation_changes).where(id: included_employee_ids, company_id: @company.id).index_by(&:id)
        existing_items = @pay_period.payroll_items.where(employee_id: included_employee_ids).index_by(&:employee_id)
        worksheet_touched = included_employee_ids.each_with_object({}) do |eid, touched|
          employee = employees_by_id[eid]
          next unless employee
          next if !finalized_batch? && excluded_employee_ids.include?(eid)
          item = existing_items[eid]
          next if !finalized_batch? && PayrollReadinessPolicy.readiness_blocker_for(pay_period: @pay_period, employee: employee, payroll_item: item)
          next if @hours_write&.will_keep?(item, source: source_key, can_keep: !finalized_batch?)

          touched[eid] = PayPeriodWorksheetDrafts::HOURS_FIELDS
        end
        @worksheet_drafts.check_change!(touched: worksheet_touched, expectation: @worksheet_expectation)
        results = { applied: [], skipped: [], errors: [] }
        seen_employee_ids = Set.new

        rows.each do |row|
          source_user_id = row["source_user_id"].to_s
          override = mapping_by_source_id[source_user_id] || {}
          include_value = override.key?(:include) || override.key?("include") ? (override[:include] || override["include"]) : true
          include_row = ActiveModel::Type::Boolean.new.cast(include_value)
          if finalized_batch? && !include_row
            results[:errors] << { source_user_id: source_user_id, error: "Finalized time tracking batch rows cannot be skipped" }
            next
          end
          unless include_row
            results[:skipped] << { source_user_id: source_user_id, reason: "excluded" }
            next
          end

          employee_id = (override[:employee_id] || override["employee_id"] || row["employee_id"]).presence
          if employee_id.blank?
            results[:errors] << { source_user_id: source_user_id, error: "Employee mapping required" }
            next
          end

          blocking_warnings = Array(row["warnings"]).reject do |warning|
            resolved_warning?(warning, employee_id)
          end
          if blocking_warnings.any?
            correction_warning = blocking_warnings.find do |warning|
              (warning["code"] || warning[:code]).in?(%w[negative_net_hours negative_net_pay_delta])
            end
            error = correction_warning ? (correction_warning["message"] || correction_warning[:message]) : "Resolve time tracking warnings before importing"
            results[:errors] << { source_user_id: source_user_id, error: error }
            next
          end

          employee = employees_by_id[employee_id.to_i]
          unless employee
            results[:errors] << { source_user_id: source_user_id, employee_id: employee_id, error: "Employee not found or inactive" }
            next
          end
          if excluded_employee_ids.include?(employee.id)
            if finalized_batch?
              results[:errors] << {
                source_user_id: source_user_id,
                employee_id: employee.id,
                error: "Finalized time tracking batch includes an employee excluded from this pay period; resolve the exclusion before importing"
              }
            else
              results[:skipped] << { source_user_id: source_user_id, employee_id: employee.id, reason: "Excluded from this pay period" }
            end
            next
          end

          if seen_employee_ids.include?(employee.id)
            results[:errors] << { source_user_id: source_user_id, employee_id: employee.id, error: "Duplicate payroll employee mapping" }
            next
          end
          seen_employee_ids.add(employee.id)

          existing_item = @pay_period.payroll_items.find_by(employee_id: employee.id)
          if (readiness_blocker = PayrollReadinessPolicy.readiness_blocker_for(pay_period: @pay_period, employee: employee, payroll_item: existing_item))
            if finalized_batch?
              results[:errors] << {
                source_user_id: source_user_id,
                employee_id: employee.id,
                error: "#{employee.full_name} — #{readiness_blocker.reason} Hours were not imported."
              }
            else
              results[:skipped] << {
                source_user_id: source_user_id,
                employee_id: employee.id,
                name: employee.full_name,
                reason: "Skipped — #{readiness_blocker.reason} Hours were not imported.",
                code: "employee_readiness_incomplete",
                missing_keys: readiness_blocker.missing_keys
              }
            end
            next
          end

          item = @pay_period.payroll_items.lock.find_or_initialize_by(employee_id: employee.id)
          source_key = current_import_source.split(":").first(3).join(":")
          if item.persisted? && HoursSources::Write.source_for(item) == source_key
            # Keep the existing duplicate-batch protection for one connection.
            results[:errors] << { source_user_id: source_user_id, employee_id: employee.id, error: "Employee already has imported time tracking hours in this pay period" }
            next
          end

          if item.variable_salary_missing?
            results[:errors] << {
              source_user_id: source_user_id,
              employee_id: employee.id,
              error: "Enter this employee's variable salary amount for the pay period before applying time tracking hours."
            }
            next
          end

          if item.new_record?
            item.company_id = @company.id
            item.employment_type = employee.payroll_compensation_on(@pay_period.end_date).employment_type
            item.pay_rate = employee.default_payroll_rate_on(@pay_period.end_date)
          end
          item.sync_default_payroll_adjustments!(employee)
          preserved_holiday_hours = item.holiday_hours.to_f
          preserved_pto_hours = item.pto_hours.to_f

          hours_error = apply_imported_hours!(
            item,
            employee,
            row,
            override,
            preserved_holiday_hours: preserved_holiday_hours,
            preserved_pto_hours: preserved_pto_hours
          ) do
            if @hours_write
              @hours_write.accept?(item, source: source_key, can_keep: !finalized_batch?)
            else
              item.hours_source_key = source_key
            end
          end
          if hours_error == :kept_saved_hours
            results[:skipped] << { employee_id: employee.id, name: employee.full_name, reason: HoursSources::Write::KEPT_SAVED_HOURS }
            next
          end
          if hours_error.present?
            results[:errors] << { source_user_id: source_user_id, employee_id: employee.id, error: hours_error }
            next
          end

          persist_mapping!(row, employee)
          item.import_source = current_import_source
          item.import_origin = "time_tracking"
          item.save!
          TimeTracking::EntryAllocationRecorder.new(
            time_tracking_import: @import,
            payroll_item: item,
            source_employee: source_employee_for(row)
          ).call if finalized_batch?
          if finalized_batch?
            item.time_tracking_entry_allocations.reset
            TimeTracking::SourceEarningsConservation.validate!(item)
            # Use the same source-pricing exemption as the compensation impact and readiness checks.
            if !PayrollCompensationImpact.applies_to?(item) && PayrollCompensationImpact.recalculation_required?(item)
              snapshot = item.calculation_context_snapshot.except(PayrollCompensationImpact::RECALCULATION_KEY)
              item.update!(calculation_context_snapshot: snapshot)
            end
          end

          results[:applied] << {
            employee_id: employee.id,
            employee_name: employee.full_name,
            regular_hours: item.hours_worked.to_f,
            overtime_hours: item.overtime_hours.to_f
          }
        end

        if results[:errors].any?
          results[:applied] = []
          raise ActiveRecord::Rollback
        end

        correction_coverage.verify_complete! if finalized_batch?
        @import.update!(
          status: "applied",
          applied_at: Time.current,
          applied_by: @applied_by,
          negative_adjustment_acknowledgement: finalized_batch? && negative_adjustment_count.positive? ? @negative_adjustment_note : nil
        )
        applied_ids = results[:applied].map { |row| row[:employee_id] }.to_set
        @worksheet_drafts.preserve_through_change!(touched: worksheet_touched.slice(*applied_ids), expectation: @worksheet_expectation)
        if finalized_batch?
          acknowledgement = AirePayrollAcknowledgement.record!(
            time_tracking_import: @import,
            status: "imported",
            occurred_at: @import.applied_at
          ) unless @import.supplemental_batch?
          acknowledgement_ids[:batch] << acknowledgement.id if acknowledgement
          acknowledgement_ids[:entries].concat(
            AirePayrollEntryAcknowledgement.record_for_import!(
              time_tracking_import: @import,
              status: "imported",
              occurred_at: @import.applied_at
            ).map(&:id)
          )
        end
      end

      results
    end

    def validate_preview_provenance!
      payload = @import.processed_payload
      if @source.source_type == "aire_services"
        policies = TimeTrackingCategoryMapping.where(time_tracking_source: @source).order(:id).map(&:attributes)
        actual = CanonicalPayload.checksum(policies)
        if (payload["category_configuration_checksum"].present? || policies.any?) && payload["category_configuration_checksum"] != actual
          raise ArgumentError, "AIRE category configuration changed; refresh this time import preview before applying it"
        end
      end
      if finalized_batch?
        validate_finalized_batch_provenance!(payload)
      elsif payload["validation_version"] != "time_summary_v1" || payload["schema_version"] != PayloadValidator::CONTRACT_VERSION
        raise ArgumentError, "Refresh this time import preview before applying it"
      end

      workweek = @pay_period.resolved_company_workweek
      snapshot = payload["legal_workweek"]
      unless workweek&.confirmed? && workweek.starts_at_minutes.to_i.zero? &&
             snapshot.is_a?(Hash) && snapshot["company_workweek_id"].to_i == workweek.id &&
             snapshot["starts_on_weekday"].to_i == workweek.starts_on_weekday &&
             snapshot["starts_at_minutes"].to_i == workweek.starts_at_minutes &&
             snapshot["timezone"].to_s == workweek.timezone.to_s
        raise ArgumentError, "The legal workweek changed; refresh this time import preview before applying it"
      end

      unless payload["start_date"].to_s == @import.start_date.iso8601 &&
             payload["end_date"].to_s == @import.end_date.iso8601 &&
             @import.start_date >= @pay_period.start_date && @import.end_date <= @pay_period.end_date
        raise ArgumentError, "The pay period dates changed; refresh this time import preview before applying it"
      end
    end

    def validate_finalized_batch_provenance!(payload)
      raw = @import.raw_payload
      PayrollBatchPayloadValidator.new(
        payload: raw,
        start_date: @import.start_date,
        end_date: @import.end_date,
        expected_source: @source.connector.source_identifier
      ).validate!
      checksum = raw.dig("export", "checksum")
      unless payload["validation_version"] == BatchImportPreviewService::VALIDATION_VERSION &&
             payload["schema_version"] == PayrollBatchPayloadValidator::CONTRACT_VERSION &&
             payload["batch_id"] == @import.external_batch_id &&
             payload["batch_checksum"] == @import.external_batch_checksum &&
             raw["batch_id"] == @import.external_batch_id &&
             checksum == @import.external_batch_checksum &&
             @import.source_payload_hash == checksum &&
             @import.contract_version == raw["schema_version"] &&
             @import.source_cutoff_at == Time.iso8601(raw.fetch("cutoff_at"))
        raise ArgumentError, "Time tracking payroll batch provenance changed; refresh and investigate before applying"
      end
    rescue PayrollBatchPayloadValidator::Error
      raise ArgumentError, "Time tracking payroll batch integrity check failed; refresh and investigate before applying"
    end

    def validate_negative_adjustment_acknowledgement!
      return unless finalized_batch? && negative_adjustment_count.positive?
      unless @acknowledge_negative_adjustments && @negative_adjustment_note.length >= 10
        raise ArgumentError, "Review the negative corrections and enter an acknowledgement note of at least 10 characters"
      end
    end

    def correction_coverage
      @correction_coverage || raise(ArgumentError, "Correction coverage requires the locked import")
    end

    def ordinary_processed_payload
      @ordinary_processed_payload ||= finalized_batch? ? correction_coverage.processed_payload : @import.processed_payload
    end

    def negative_adjustment_count
      ordinary_processed_payload["negative_adjustment_count"].to_i
    end

    def finalized_batch?
      @import.finalized_batch?
    end

    def resolved_warning?(warning, employee_id)
      warning_code = warning.respond_to?(:[]) ? warning["code"] || warning[:code] : nil

      case warning_code
      when "unmatched_employee"
        employee_id.present?
      when "unmapped_wage_rate"
        # Wage-rate mappings are supplied at apply time, so the stale preview warning
        # should not block before build_wage_rate_entries can validate the mapping.
        true
      else
        false
      end
    end

    def apply_imported_hours!(item, employee, row, override, preserved_holiday_hours:, preserved_pto_hours:)
      if finalized_batch? && [ row["total_hours"], row["regular_hours"], row["overtime_hours"] ].any? { |value| value.to_d.negative? }
        return "This time tracking correction produces negative payroll hour totals; use the payroll correction workflow instead."
      end

      categories = Array(row["categories"] || row[:categories]).select do |category|
        if finalized_batch?
          %w[total_hours regular_hours overtime_hours].any? { |field| (category[field] || category[field.to_sym]).to_d.nonzero? }
        else
          category_total_hours(category).positive?
        end
      end
      # An older saved preview predates source-line worksheet metadata. Derive
      # it from the validated frozen batch, never from caller-supplied references.
      if finalized_batch?
        frozen_categories = SourceCategoryBuckets.call(source_employee_for(row).fetch("adjustments")).map(&:deep_stringify_keys)
        categories = categories.map do |category|
          category = category.deep_stringify_keys
          frozen = frozen_categories.find do |candidate|
            mapping_identity(candidate["source_category_id"], candidate["key"], candidate["name"], nil, candidate["source_kinds"].join(",")) ==
              mapping_identity(category["source_category_id"], category["key"], category["name"], nil, Array(category["source_kinds"]).join(","))
          end
          raise ArgumentError, "Frozen source earning dimension changed; refresh the import" unless frozen &&
            %w[total_hours regular_hours overtime_hours].all? { |field| frozen[field].to_d == category[field].to_d }
          category.merge("source_lines" => frozen["source_lines"])
        end
      end
      active_rates = @pay_period.late_hours_run&.wage_rates_for(employee) || employee.wage_rates_on(@pay_period.end_date)
      if finalized_batch?
        supplied_keys = wage_rate_overrides_by_category_key(override).keys
        known_keys = categories.flat_map { |category| category_override_keys(category) }
        unless (supplied_keys - known_keys).empty?
          raise ArgumentError, "An earning mapping does not match this frozen source dimension; refresh the import"
        end
      end
      basis = employee.payroll_compensation_on(@pay_period.end_date)
      uses_multi_rate = basis.hourly_pay_basis? && categories.any? &&
                        (finalized_batch? || active_rates.length > 1 || active_rates.any? { |rate| rate.rate.nil? } ||
                          wage_rate_overrides_by_category_key(override).any?)
      # Unset rates are setup placeholders, not zero-dollar earning types. Keep
      # them in the mapping-required decision above, but never serialize them.
      active_rates = active_rates.reject { |rate| rate.rate.nil? }
      if finalized_batch? && finalized_payroll_gross_delta(categories, active_rates, override, OvertimePremium.multiplier(basis.employment_type)).negative?
        return "This time tracking correction produces a negative Cornerstone payroll gross adjustment; use the payroll correction workflow instead."
      end

      unless uses_multi_rate
        return :kept_saved_hours unless yield

        item.clear_wage_rate_hours!
        item.hours_worked = row["regular_hours"].to_f
        item.overtime_hours = row["overtime_hours"].to_f
        item.holiday_hours = preserved_holiday_hours
        item.pto_hours = preserved_pto_hours
        return nil
      end

      entries_or_error = if finalized_batch?
        build_finalized_batch_wage_rate_entries(
          item,
          categories,
          active_rates,
          override,
          preserved_holiday_hours: preserved_holiday_hours,
          preserved_pto_hours: preserved_pto_hours
        )
      else
        build_wage_rate_entries(
          item,
          categories,
          active_rates,
          override,
          preserved_holiday_hours: preserved_holiday_hours,
          preserved_pto_hours: preserved_pto_hours
        )
      end
      return entries_or_error if entries_or_error.is_a?(String)
      return :kept_saved_hours unless yield

      item.wage_rate_hours = entries_or_error
      item.hours_worked = entries_or_error.sum { |entry| entry[:regular_hours].to_f }
      item.overtime_hours = entries_or_error.sum { |entry| entry[:overtime_hours].to_f }
      item.holiday_hours = entries_or_error.sum { |entry| entry[:holiday_hours].to_f }
      item.pto_hours = entries_or_error.sum { |entry| entry[:pto_hours].to_f }
      nil
    end

    def build_finalized_batch_wage_rate_entries(item, categories, active_rates, override, preserved_holiday_hours:, preserved_pto_hours:)
      override_by_category_key = wage_rate_overrides_by_category_key(override)
      hours_by_dimension = Hash.new { |hash, key| hash[key] = { regular_hours: 0.0, overtime_hours: 0.0, source_lines: [] } }

      categories.each do |category|
        rate = wage_rate_for_category(category, active_rates, override_by_category_key)
        return "Map #{category_name(category)} to one of this employee's payroll earning types before importing." unless rate

        source_kind = Array(category["source_kinds"] || category[:source_kinds]).first || "current"
        original_work_dates = Array(category["original_work_dates"] || category[:original_work_dates]).map(&:to_s).sort
        # Current-period lines that resolve to the same rate share one earning
        # line (e.g. Flight and Solo both paid at Flight Hours). Carryover and
        # correction lines keep their date range, which their labels show.
        dimension = source_kind == "current" ? [ rate.id, source_kind, nil, nil ] : [ rate.id, source_kind, original_work_dates.first, original_work_dates.last ]
        bucket = hours_by_dimension[dimension]
        bucket[:regular_hours] += category_regular_hours(category)
        bucket[:overtime_hours] += category_overtime_hours(category)
        bucket[:source_lines].concat(Array(category["source_lines"] || category[:source_lines]))
      end

      preserved_by_rate_id = finalized_preserved_hours_by_rate_id(
        item,
        active_rates,
        preserved_holiday_hours: preserved_holiday_hours,
        preserved_pto_hours: preserved_pto_hours
      )
      rates_by_id = active_rates.index_by(&:id)
      dimensions = hours_by_dimension.keys.sort_by { |rate_id, source_kind, first_date, _last_date| [ rate_id, source_kind, first_date.to_s ] }
      primary_rate_ids = Set.new
      entries = dimensions.map do |(rate_id, source_kind, first_date, last_date)|
        rate = rates_by_id.fetch(rate_id)
        preserved = preserved_by_rate_id.delete(rate_id) || { holiday_hours: 0.0, pto_hours: 0.0 }
        imported = hours_by_dimension.fetch([ rate_id, source_kind, first_date, last_date ])
        is_primary = rate.is_primary && primary_rate_ids.add?(rate.id)
        {
          source_bucket_key: CanonicalPayload.checksum({ "rate_id" => rate.id, "source_lines" => imported[:source_lines].sort_by { |line| [ line["source_time_entry_id"].to_s, line["line_key"].to_s ] } }.deep_stringify_keys),
          source_lines: imported[:source_lines],
          employee_wage_rate_id: rate.id,
          label: finalized_rate_label(rate, source_kind: source_kind, first_date: first_date, last_date: last_date),
          rate: rate.rate.to_f,
          regular_hours: round_hours(imported[:regular_hours]),
          overtime_hours: round_hours(imported[:overtime_hours]),
          holiday_hours: round_hours(preserved[:holiday_hours]),
          pto_hours: round_hours(preserved[:pto_hours]),
          is_primary: is_primary,
          active: rate.active
        }
      end

      preserved_by_rate_id.each do |rate_id, preserved|
        next if preserved.values.all?(&:zero?)

        rate = rates_by_id.fetch(rate_id)
        entries << {
          employee_wage_rate_id: rate.id,
          label: rate.label,
          rate: rate.rate.to_f,
          regular_hours: 0.0,
          overtime_hours: 0.0,
          holiday_hours: round_hours(preserved[:holiday_hours]),
          pto_hours: round_hours(preserved[:pto_hours]),
          is_primary: rate.is_primary,
          active: rate.active
        }
      end

      entries
    end

    def finalized_preserved_hours_by_rate_id(item, active_rates, preserved_holiday_hours:, preserved_pto_hours:)
      active_rate_ids = active_rates.map(&:id).to_set
      preserved = Hash.new { |hash, key| hash[key] = { holiday_hours: 0.0, pto_hours: 0.0 } }
      item.wage_rate_hours.each do |entry|
        rate_id = entry["employee_wage_rate_id"].presence&.to_i
        next unless active_rate_ids.include?(rate_id)

        preserved[rate_id][:holiday_hours] += entry["holiday_hours"].to_f
        preserved[rate_id][:pto_hours] += entry["pto_hours"].to_f
      end

      preservation_rate = active_rates.find(&:is_primary) || active_rates.first
      if preservation_rate
        preserved[preservation_rate.id][:holiday_hours] += [
          preserved_holiday_hours.to_f - preserved.values.sum { |hours| hours[:holiday_hours] },
          0.0
        ].max
        preserved[preservation_rate.id][:pto_hours] += [
          preserved_pto_hours.to_f - preserved.values.sum { |hours| hours[:pto_hours] },
          0.0
        ].max
      end
      preserved
    end

    def finalized_rate_label(rate, source_kind:, first_date:, last_date:)
      provenance = case source_kind
      when "carryover"
        "carryover from #{date_range_label(first_date, last_date)}"
      when "correction"
        "correction for #{date_range_label(first_date, last_date)}"
      else
        "current period"
      end
      "#{rate.label} · #{@source.connector.aire_policy? ? 'AIRE' : @source.name} #{provenance} · $#{format('%.2f', rate.rate.to_f)}/hr"
    end

    def date_range_label(first_date, last_date)
      return "prior period" if first_date.blank?

      first = Date.iso8601(first_date)
      last = Date.iso8601(last_date.presence || first_date)
      return first.strftime("%b %-d, %Y") if first == last

      "#{first.strftime('%b %-d')}–#{last.strftime('%b %-d, %Y')}"
    rescue Date::Error
      first_date.to_s
    end

    def build_wage_rate_entries(item, categories, active_rates, override, preserved_holiday_hours:, preserved_pto_hours:)
      override_by_category_key = wage_rate_overrides_by_category_key(override)
      existing_by_rate_id = item.wage_rate_hours.index_by { |entry| entry["employee_wage_rate_id"].presence&.to_i }
      category_hours_by_rate_id = Hash.new { |hash, key| hash[key] = { regular_hours: 0.0, overtime_hours: 0.0 } }
      preserved_scalar_hours = preserved_scalar_hours_by_rate_id(
        existing_by_rate_id,
        active_rates,
        preserved_holiday_hours: preserved_holiday_hours,
        preserved_pto_hours: preserved_pto_hours
      )

      categories.each do |category|
        rate = wage_rate_for_category(category, active_rates, override_by_category_key)
        return "Map #{category_name(category)} to one of this employee's payroll earning types before importing." unless rate

        bucket = category_hours_by_rate_id[rate.id]
        bucket[:regular_hours] += category_regular_hours(category)
        bucket[:overtime_hours] += category_overtime_hours(category)
      end

      active_rates.map do |rate|
        existing = existing_by_rate_id[rate.id] || {}
        imported = category_hours_by_rate_id[rate.id]
        preserved_scalar = preserved_scalar_hours[rate.id]
        {
          employee_wage_rate_id: rate.id,
          label: rate.label,
          rate: rate.rate.to_f,
          regular_hours: round_hours(imported[:regular_hours]),
          overtime_hours: round_hours(imported[:overtime_hours]),
          holiday_hours: round_hours(existing["holiday_hours"].to_f + preserved_scalar[:holiday_hours]),
          pto_hours: round_hours(existing["pto_hours"].to_f + preserved_scalar[:pto_hours]),
          is_primary: rate.is_primary,
          active: rate.active
        }
      end
    end

    def preserved_scalar_hours_by_rate_id(existing_by_rate_id, active_rates, preserved_holiday_hours:, preserved_pto_hours:)
      preservation_rate = active_rates.find(&:is_primary) || active_rates.first
      active_rate_ids = active_rates.map(&:id)
      retained_existing_entries = existing_by_rate_id.slice(*active_rate_ids).values
      existing_holiday_hours = retained_existing_entries.sum { |entry| entry["holiday_hours"].to_f }
      existing_pto_hours = retained_existing_entries.sum { |entry| entry["pto_hours"].to_f }
      holiday_remainder = [ preserved_holiday_hours.to_f - existing_holiday_hours, 0.0 ].max
      pto_remainder = [ preserved_pto_hours.to_f - existing_pto_hours, 0.0 ].max

      Hash.new { |hash, key| hash[key] = { holiday_hours: 0.0, pto_hours: 0.0 } }.tap do |hours_by_rate_id|
        if preservation_rate.present?
          hours_by_rate_id[preservation_rate.id] = {
            holiday_hours: holiday_remainder,
            pto_hours: pto_remainder
          }
        end
      end
    end

    def wage_rate_overrides_by_category_key(override)
      Array(override[:wage_rate_mappings] || override["wage_rate_mappings"]).each_with_object({}) do |mapping, acc|
        mapping = mapping.to_unsafe_h if mapping.respond_to?(:to_unsafe_h)
        mapping = mapping.to_h if mapping.respond_to?(:to_h)
        rate_id = mapping["employee_wage_rate_id"] || mapping[:employee_wage_rate_id]
        if finalized_batch? && rate_id.blank?
          raise ArgumentError, "Select an earning type for every supplied finalized source dimension"
        end
        next if rate_id.blank?
        if finalized_batch? && !(mapping["source_kind"] || mapping[:source_kind]).to_s.in?(TimeTrackingEntryAllocation::SOURCE_KINDS)
          raise ArgumentError, "Retain the exact source kind for each finalized earning mapping; refresh this import"
        end

        effective_rate_cents = mapping["source_effective_rate_cents"] || mapping[:source_effective_rate_cents]
        identity = mapping_identity(
          mapping["source_category_id"] || mapping[:source_category_id],
          mapping["source_category_key"] || mapping[:source_category_key],
          mapping["source_category_name"] || mapping[:source_category_name],
          effective_rate_cents,
          mapping["source_kind"] || mapping[:source_kind]
        )
        if identity.present? && acc.key?(identity)
          raise ArgumentError, "Conflicting earning mappings; map each source dimension exactly once"
        end
        acc[identity] = rate_id.to_i if identity.present?

        if !finalized_batch? && effective_rate_cents.blank?
          [
            mapping["source_category_id"] || mapping[:source_category_id],
            mapping["source_category_key"] || mapping[:source_category_key],
            mapping["source_category_name"] || mapping[:source_category_name]
          ].compact_blank.each do |value|
            acc[normalize_match_key(value)] = rate_id.to_i
          end
        end
      end
    end

    def wage_rate_for_category(category, active_rates, override_by_category_key)
      policy = @source.source_type == "aire_services" && TimeTrackingCategoryMapping.find_by(time_tracking_source: @source,
        source_category_key: TimeTrackingCategoryMapping.category_key(category), import_enabled: true)
      if policy
        rate = policy.matching_rate(active_rates)
        raise ArgumentError, "#{policy.source_category_key} requires this employee's active #{policy.required_rate_description} rate; configure that rate before importing" unless rate
        return rate
      end
      override_rate_id = category_override_keys(category).filter_map { |key| override_by_category_key[key] }.first
      return active_rates.find { |rate| rate.id == override_rate_id } if override_rate_id.present?

      preview_rate_id = category["employee_wage_rate_id"] || category[:employee_wage_rate_id]
      matched = active_rates.find { |rate| rate.id == preview_rate_id.to_i } if preview_rate_id.present?
      return matched if matched

      label_match = label_wage_rate_for_category(category, active_rates)
      return label_match if label_match

      effective_rate_cents = category["effective_rate_cents"] || category[:effective_rate_cents]
      return if finalized_batch? || effective_rate_cents.blank?

      matches_by_rate = active_rates.select { |rate| wage_rate_cents(rate) == effective_rate_cents.to_i }
      matches_by_rate.one? ? matches_by_rate.first : nil
    end

    def wage_rate_cents(rate)
      return if rate.rate.nil?

      (BigDecimal(rate.rate.to_s) * 100).round.to_i
    rescue ArgumentError
      nil
    end

    def category_override_keys(category)
      identity = mapping_identity(
        category["source_category_id"] || category[:source_category_id],
        category["key"] || category[:key],
        category["name"] || category[:name],
        category["effective_rate_cents"] || category[:effective_rate_cents],
        Array(category["source_kinds"] || category[:source_kinds]).join(",")
      )
      return [ identity ] if finalized_batch?

      [ identity ] + [
        category["source_category_id"] || category[:source_category_id],
        category["key"] || category[:key],
        category["name"] || category[:name]
      ].compact_blank.map { |value| normalize_match_key(value) }
    end

    def label_wage_rate_for_category(category, active_rates)
      candidates = wage_rate_label_candidates(category)
      matches = active_rates.select do |rate|
        rate_key = normalize_match_key(rate.label)
        candidates.any? { |candidate| candidate == rate_key || source_prefixed_candidate_matches_rate?(candidate, rate_key) }
      end

      matches.one? ? matches.first : nil
    end

    def wage_rate_label_candidates(category)
      [ category["key"] || category[:key], category["name"] || category[:name] ]
        .compact_blank
        .map { |value| normalize_match_key(value) }
        .reject(&:blank?)
        .uniq
    end

    def source_prefixed_candidate_matches_rate?(candidate, rate_key)
      candidate_tokens = candidate.split
      rate_tokens = rate_key.split
      return false if rate_tokens.length < 2
      return false if candidate_tokens.length <= rate_tokens.length

      candidate_tokens.last(rate_tokens.length) == rate_tokens
    end

    def category_total_hours(category)
      (category["total_hours"] || category[:total_hours] || category["hours"] || category[:hours]).to_f
    end

    def category_regular_hours(category)
      (category["regular_hours"] || category[:regular_hours]).to_f
    end

    def category_overtime_hours(category)
      (category["overtime_hours"] || category[:overtime_hours]).to_f
    end

    def category_name(category)
      category["name"] || category[:name] || "this source category"
    end

    def finalized_payroll_gross_delta(categories, active_rates, override, overtime_multiplier)
      override_by_category_key = wage_rate_overrides_by_category_key(override)
      categories.sum do |category|
        wage_rate = wage_rate_for_category(category, active_rates, override_by_category_key)
        next 0.to_d unless wage_rate

        rate = wage_rate.rate.to_d
        (category_regular_hours(category).to_d * rate) +
          (category_overtime_hours(category).to_d * rate * overtime_multiplier)
      end
    end

    def normalize_match_key(value)
      value.to_s.downcase.gsub(/[^a-z0-9]+/, " ").squish
    end

    def mapping_identity(source_category_id, source_category_key, source_category_name, effective_rate_cents, source_kind = nil)
      values = [ source_category_id, source_category_key, source_category_name ].map { |value| normalize_match_key(value) }
      return if values.all?(&:blank?)

      [ values.join("|"), (effective_rate_cents unless finalized_batch?), normalize_match_key(source_kind) ].compact_blank.join("|")
    end

    def round_hours(value)
      BigDecimal(value.to_s).round(2).to_f
    end

    def import_source_key
      suffix = finalized_batch? ? ":#{@import.external_batch_id}" : nil
      "time_tracking:#{@source.source_type}:#{@source.id}#{suffix}"
    end

    def persist_mapping!(row, employee)
      source_user_uuid = row["source_user_uuid"].presence
      lookup_attrs = {
        company: @company,
        time_tracking_source: @source,
        source_user_id: row["source_user_id"].to_s
      }
      mapping = TimeTrackingEmployeeMapping.resolve_source_identity!(
        company: @company,
        source: @source,
        source_user_id: row["source_user_id"],
        source_user_uuid: source_user_uuid
      )
      mapping ||= find_or_create_mapping!(lookup_attrs, employee)
      mapping.update!(
        employee: employee,
        source_user_id: row["source_user_id"].to_s,
        source_user_uuid: source_user_uuid,
        source_email: row["source_email"],
        source_display_name: row["source_display_name"]
      )
    end

    def source_employee_for(row)
      @source_employees_by_id ||= correction_coverage.ordinary_employees.index_by { |employee| employee.fetch("source_user_id").to_s }
      @source_employees_by_id.fetch(row.fetch("source_user_id").to_s)
    end

    def find_or_create_mapping!(lookup_attrs, employee)
      TimeTrackingEmployeeMapping.find_by(lookup_attrs) || create_mapping!(lookup_attrs, employee)
    rescue ActiveRecord::RecordNotUnique
      TimeTrackingEmployeeMapping.find_by!(lookup_attrs)
    end

    def create_mapping!(lookup_attrs, employee)
      TimeTrackingEmployeeMapping.transaction(requires_new: true) do
        TimeTrackingEmployeeMapping.create!(lookup_attrs.merge(employee: employee))
      end
    end
  end
end
