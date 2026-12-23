# frozen_string_literal: true

module TimeTracking
  class ReconcileCommittedImportService
    HISTORICAL_ROUNDING_TOLERANCE = BigDecimal("0.05")

    class RowMismatch < ArgumentError
      attr_reader :source_user_id, :employee_id

      def initialize(message, source_user_id:, employee_id:)
        super(message)
        @source_user_id = source_user_id.to_s
        @employee_id = employee_id
      end
    end

    def initialize(import:, mappings:, reconciled_by:, reconciliation_note:)
      @import = import
      @mappings = Array(mappings)
      @actor = reconciled_by
      @note = reconciliation_note.to_s.strip
      @pay_period = import.pay_period
      @company = @pay_period.company
      @source = import.time_tracking_source
    end

    def call
      raise ArgumentError, "Enter a reconciliation note of at least 10 characters" if note.length < 10

      ids = { batch: [], entries: [] }
      # Organization and Company come before the pay period (canonical order),
      # so the ownership check serializes with a first begin_activation.
      results = PayPeriod.transaction do
        Timekeeping::PeriodOwnershipFence.lock_company_for_external_write!(pay_period.company_id)
        pay_period.with_lock { reconcile_locked!(ids) }
      end
      AirePayrollAcknowledgement.dispatch_pending!(ids: ids[:batch]) if ids[:batch].any?
      AirePayrollEntryAcknowledgement.dispatch_pending!(ids: ids[:entries]) if ids[:entries].any?
      results
    end

    private

    attr_reader :import, :mappings, :actor, :note, :pay_period, :company, :source

    def reconcile_locked!(ids)
      Timekeeping::PeriodOwnershipFence.require_external_writable!(pay_period: pay_period)
      # The enclosing payroll transaction retains this lock through all writes.
      raise ArgumentError, "Time tracking source is inactive" unless source.lock!.active?
      source.connector.require!(:finalized_batch_v2)
      source.connector.require!(:exact_line_receipts_v2)
      unless pay_period.committed? && !pay_period.voided?
        raise ArgumentError, "Historical reconciliation requires a committed, active pay period"
      end

      import.with_lock(requires_new: true) do
        raise ArgumentError, "Only a previewed finalized time tracking batch can be reconciled" unless import.status == "previewed" && import.finalized_batch?
        if AirePayrollCalendarPeriod.superseded_batch?(source: source, batch_id: import.external_batch_id)
          raise ArgumentError, "This time tracking batch was replaced when its lock was reopened. Wait for the new lock."
        end
        validate_provenance!

        rows = Array(import.processed_payload.fetch("rows"))
        mapping_by_source_id = mappings.index_by { |mapping| value(mapping, :source_user_id).to_s }
        seen_employee_ids = Set.new
        linked = []
        rounding_exceptions = []

        rows.each do |row|
          source_user_id = row.fetch("source_user_id").to_s
          employee_id = value(mapping_by_source_id[source_user_id] || {}, :employee_id).presence&.to_i || row["employee_id"].presence&.to_i
          raise ArgumentError, "Map every AIRE employee before reconciling" unless employee_id
          raise ArgumentError, "The same payroll employee cannot be linked to two AIRE employees" unless seen_employee_ids.add?(employee_id)

          employee = Employee.find_by(id: employee_id, company_id: company.id)
          raise ArgumentError, "Mapped payroll employee was not found" unless employee
          item = pay_period.payroll_items.find_by(employee_id: employee.id)
          raise ArgumentError, "#{employee.full_name} does not have a payroll item in this committed period" unless item
          rounding_exception = validate_hours!(item, row, employee)
          rounding_exceptions << rounding_exception if rounding_exception
          persist_mapping!(row, employee)
          EntryAllocationRecorder.new(
            time_tracking_import: import,
            payroll_item: item,
            source_employee: source_employee_for(source_user_id)
          ).call
          linked << { employee_id: employee.id, employee_name: employee.full_name, payroll_item_id: item.id }
        end

        import.update!(
          status: "applied",
          applied_at: Time.current,
          applied_by: actor,
          reconciled_at: Time.current,
          reconciled_by: actor,
          reconciliation_note: note,
          reconciliation_exceptions: rounding_exceptions
        )
        ids[:batch] << AirePayrollAcknowledgement.record!(
          time_tracking_import: import,
          status: "committed",
          occurred_at: pay_period.committed_at || import.reconciled_at
        ).id unless import.supplemental_batch?
        ids[:entries].concat(record_entry_lifecycle!.map(&:id))

        { reconciled: linked, rounding_exceptions: rounding_exceptions, errors: [] }
      end
    end

    def validate_provenance!
      raw = import.raw_payload
      PayrollBatchPayloadValidator.new(
        payload: raw,
        start_date: import.start_date,
        end_date: import.end_date,
        expected_source: source.connector.source_identifier,
        allow_legacy_uncategorized: true
      ).validate!
      checksum = raw.dig("export", "checksum")
      valid = import.processed_payload["validation_version"] == BatchImportPreviewService::VALIDATION_VERSION &&
        import.external_batch_id == raw["batch_id"] && import.external_batch_checksum == checksum &&
        import.source_payload_hash == checksum && import.contract_version == raw["schema_version"]
      raise ArgumentError, "Time tracking payroll batch provenance changed; refresh and investigate" unless valid
    rescue PayrollBatchPayloadValidator::Error
      raise ArgumentError, "Time tracking payroll batch integrity check failed; refresh and investigate"
    end

    def validate_hours!(item, row, employee)
      expected_regular = BigDecimal(row.fetch("regular_hours").to_s).round(2)
      expected_overtime = BigDecimal(row.fetch("overtime_hours").to_s).round(2)
      actual_regular = item.hours_worked.to_d.round(2)
      actual_overtime = item.overtime_hours.to_d.round(2)
      return if actual_regular == expected_regular && actual_overtime == expected_overtime

      regular_difference = actual_regular - expected_regular
      overtime_difference = actual_overtime - expected_overtime
      total_difference = regular_difference + overtime_difference
      if [ regular_difference, overtime_difference, total_difference ].all? { |difference| difference.abs <= HISTORICAL_ROUNDING_TOLERANCE }
        return {
          "source_user_id" => row.fetch("source_user_id").to_s,
          "employee_id" => employee.id,
          "employee_name" => employee.full_name,
          "aire_regular_hours" => format("%.2f", expected_regular),
          "cornerstone_regular_hours" => format("%.2f", actual_regular),
          "regular_difference_hours" => format("%+.2f", regular_difference),
          "aire_overtime_hours" => format("%.2f", expected_overtime),
          "cornerstone_overtime_hours" => format("%.2f", actual_overtime),
          "overtime_difference_hours" => format("%+.2f", overtime_difference),
          "total_difference_hours" => format("%+.2f", total_difference)
        }
      end

      raise RowMismatch.new(
        "#{employee.full_name} does not reconcile: Cornerstone has #{format('%.2f', actual_regular)} regular / #{format('%.2f', actual_overtime)} overtime hours, " \
          "but AIRE has #{format('%.2f', expected_regular)} regular / #{format('%.2f', expected_overtime)}",
        source_user_id: row.fetch("source_user_id"),
        employee_id: employee.id
      )
    end

    def persist_mapping!(row, employee)
      mapping_attributes = {
        employee: employee,
        source_user_id: row.fetch("source_user_id").to_s,
        source_user_uuid: TimeTrackingEmployeeMapping.normalize_uuid(row["source_user_uuid"]),
        source_email: row["source_email"],
        source_display_name: row["source_display_name"]
      }
      TimeTrackingEmployeeMapping.transaction(requires_new: true) do
        mapping = resolve_mapping(row)
        mapping ||= TimeTrackingEmployeeMapping.new(company: company, time_tracking_source: source)
        mapping.update!(mapping_attributes)
      end
    rescue ActiveRecord::RecordNotUnique
      mapping = resolve_mapping(row)
      raise unless mapping

      mapping.update!(mapping_attributes)
    end

    def record_entry_lifecycle!
      allocations = import.time_tracking_entry_allocations.to_a
      acknowledgements = AirePayrollEntryAcknowledgement.record_for_import!(
        time_tracking_import: import,
        status: "committed",
        occurred_at: pay_period.committed_at || import.reconciled_at,
        source_event_prefix: "reconciliation",
        allocations: allocations
      )
      allocations_by_item = allocations.group_by(&:payroll_item_id)
      items = pay_period.payroll_items
        .where(id: allocations_by_item.keys)
        .includes(:check_events)
        .to_a
      payment_acknowledgements = items.flat_map do |item|
        if item.voided? && item.payroll_included?
          cancellation = item.check_events.select { |event| event.check_number == item.check_number && event.payment_cancellation? }.max_by(&:id)
          if cancellation && allocations_by_item.fetch(item.id, []).any? { |row| !PaymentCancellationBridge.valid_original_receipt?(item, row) }
            raise ArgumentError, "The original exact check receipt is missing for these source lines; review cancellation before reconciling history"
          end
          next cancellation ? AirePayrollEntryAcknowledgement.record_for_check_event!(check_event: cancellation, status: "payment_cancelled") : []
        end
        status = { "prepared" => "payment_prepared", "printed" => "payment_prepared", "delivered" => "payment_issued", "voided" => "payment_voided" }[item.check_status]
        item_allocations = allocations_by_item.fetch(item.id, [])
        next [] unless status && item_allocations.any?

        event_type = if status == "payment_prepared" && item.check_status == "prepared"
          "prepared"
        else
          { "payment_prepared" => "printed", "payment_issued" => "delivered", "payment_voided" => "voided" }.fetch(status)
        end
        event = item.check_events
          .select { |candidate| candidate.event_type == event_type && candidate.check_number == item.check_number }
          .max_by { |candidate| [ candidate.created_at, candidate.id ] }
        AirePayrollEntryAcknowledgement.record_for_import!(
          time_tracking_import: import,
          status: status,
          occurred_at: event&.created_at || payment_state_timestamp(item, status),
          payment_method: "paper_check",
          payment_reference: item.check_number,
          source_event_prefix: "reconciliation_payment_#{item.id}",
          payroll_item_id: item.id,
          allocations: item_allocations
        )
      end
      acknowledgements + payment_acknowledgements
    end

    def source_employee_for(source_user_id)
      @source_employees ||= Array(import.raw_payload.fetch("employees")).index_by { |employee| employee.fetch("source_user_id").to_s }
      @source_employees.fetch(source_user_id)
    end

    def resolve_mapping(row)
      TimeTrackingEmployeeMapping.resolve_source_identity!(
        company: company,
        source: source,
        source_user_id: row.fetch("source_user_id"),
        source_user_uuid: row["source_user_uuid"]
      )
    end

    def payment_state_timestamp(item, status)
      return item.check_prepared_at || item.check_printed_at if status == "payment_prepared" && (item.check_prepared_at || item.check_printed_at)
      return item.voided_at if status == "payment_voided" && item.voided_at

      import.reconciled_at
    end

    def value(hash, key)
      hash[key] || hash[key.to_s]
    end
  end
end
