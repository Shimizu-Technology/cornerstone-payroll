# frozen_string_literal: true

module Timekeeping
  class AireShadowComparator
    class Refused < StandardError; end

    SALARY_EARNING_CATEGORIES = %w[salary bonus tips service_charge other non_taxable].freeze

    def initialize(company:, pay_period:, batch_id:, payload: nil, exceptions: [], shifts: nil)
      @company_id = company.is_a?(Company) ? company.id : company
      @period_id = pay_period.is_a?(PayPeriod) ? pay_period.id : pay_period
      @batch_id = batch_id
      @adapter = payload.nil? ? Batch::Stored.new : Batch::Snapshot.new(payload)
      @exceptions = exceptions.deep_dup
      @shifts = shifts&.deep_dup
    end

    def call
      ReadOnly.run do
        TenantScope.with_company(@company_id) do
          @period = PayPeriod.readonly.find_by!(company_id: @company_id, id: @period_id)
          verify_period!
          @batch = Batch.new(@period, @batch_id, @adapter)
          @facts = @shifts&.group_by { |row| [ row.fetch("source_time_entry_id").to_s, row.fetch("line_key").to_s ] }
            &.transform_values(&:sole)
          @report = Report.new(@period, @batch.checksum, @exceptions)
          @delivery = Delivery.new(@report)
          reconcile
          @report.finish(@delivery.finish)
        end
      end
    rescue StandardError
      # Validator and payroll exceptions can contain free text or identity.
      raise Refused, "AIRE shadow refused invalid or incomplete evidence", cause: nil
    end

    private

    def verify_period!
      start = @period.start_date
      finish = start.day == 1 ? start.change(day: 15) : start.end_of_month
      week = @period.resolved_company_workweek
      raise Refused unless @period.committed? && !@period.voided? && @period.regular_cycle? && @period.regular_run? &&
        [ 1, 16 ].include?(start.day) && @period.end_date == finish && week&.confirmed? &&
        week.company_id == @company_id && week.starts_on_weekday.zero? && week.starts_at_minutes.zero? &&
        week.timezone == "Pacific/Guam" && !CompanyWorkweek.custom_overtime_thresholds?(week)
      raise Refused if CompanyModuleSwitch.open.exists?(company_id: @company_id, key: "timekeeping.phone_clock")
    end

    def reconcile
      @items = @period.payroll_items.readonly.includes(:employee, :check_events, :direct_deposit_payment_confirmation,
        :payroll_item_field_entries, :payroll_item_earnings, :payroll_item_deductions).order(:id).to_a
      raise Refused if @items.empty? || @items.any? { |item| item.company_id != @company_id || item.employee.company_id != @company_id }

      @matcher = TimeTracking::CategoryRateMatcher.new(source: @batch.source, employee_ids: @items.map(&:employee_id))
      @allocations = TimeTrackingEntryAllocation.where(pay_period_id: @period.id).order(:id).group_by(&:source_user_id)
      @matched = Set.new
      @batch.compare_totals(@report, nil, @batch.payload.fetch("summary"), @batch.payload.fetch("employees").flat_map { |row| row.fetch("adjustments") })
      @batch.workers.each { |id, source| compare_worker(id, source) }
      @items.each do |item|
        worker = "P#{item.employee_id}"
        @report.record(worker, salaried_non_clocked?(item) ? "salaried_non_clocked_worker" : "payroll_only_worker", false,
          item_id: item.id)
        @delivery.add(worker, item, nil)
      end
      @allocations.values.flatten.each { |row| @report.record(nil, "extra_allocation", false, allocation_id: row.id) }
      raise Refused if @facts&.any?
    end

    def compare_worker(id, source)
      worker = "W#{Digest::SHA256.hexdigest([ @batch.checksum, id ].join("/"))[0, 16]}"
      @batch.compare_totals(@report, worker, source, source.fetch("adjustments")) if source.key?("total_hours")
      mapping = TimeTrackingEmployeeMapping.resolve_source_identity!(company: @period.company, source: @batch.source,
        source_user_id: id, source_user_uuid: source["source_user_uuid"])
      holds = Array(source["holds"])
      holds.each_with_index do |hold, index|
        hours = Policy.worked_ot(hold)
        @report.record(worker, hours.positive? ? "worked_overtime_held" : "excluded_entry", hours.zero?,
          line: index + 1, hours: hold.fetch("held_total_hours").to_d.to_s("F"),
          authorization: hours.positive? ? hold.fetch("reason") : nil)
      end
      unless mapping
        @report.record(worker, "unmapped_worker", false, lines: unmatched_lines(source))
        return
      end

      items = @items.select { |item| item.employee_id == mapping.employee_id }
      unique = @matched.add?(mapping.employee_id)
      if unique && source.fetch("adjustments").empty? && items.empty? && holds.any? && holds.all? { |row| Policy.worked_ot(row).zero? }
        @report.record(worker, "excluded_only", true)
        return
      end
      unless unique && items.one?
        @report.record(worker, "roster_mismatch", false, employee_id: mapping.employee_id, item_count: items.size,
          lines: unmatched_lines(source))
        return
      end

      item = @items.delete(items.sole)
      @report.record(worker, "roster", true, employee_id: item.employee_id, item_id: item.id)
      allocations = Array(@allocations.delete(id)).group_by { |row| [ row.source_time_entry_id, row.line_key ] }.transform_values(&:sole)
      net = Projection.new(report: @report, worker: worker, item: item, batch: @batch, matcher: @matcher,
        facts: @facts).call(source, allocations)
      allocations.each_value { |row| @report.record(worker, "extra_allocation", false, allocation_id: row.id) }
      @delivery.add(worker, item, net)
    end

    # An unmatched payroll worker is only "salaried, paid without clocked time" when every source agrees. The
    # committed item, the employee, the compensation in force at period end and any calculation snapshot must all
    # say salary, no AIRE mapping or allocation may exist, and nothing on the item may bill worked time.
    # Nominal hours_worked (a salaried schedule item carries e.g. 88.0) is deliberately not tested: the salary
    # calculator never bills it. Hourly pay would instead show as OT/holiday/PTO hours, wage-rate buckets, an
    # hourly earning or an external timekeeping source, and each of those disqualifies the item.
    # Field entries carry money only (no hours); the calculator turns them into earnings, which are checked below.
    def salaried_non_clocked?(item)
      salaried_everywhere?(item) && no_billed_worked_time?(item) &&
        !TimeTrackingEmployeeMapping.exists?(company_id: @company_id, time_tracking_source_id: @batch.source.id,
          employee_id: item.employee_id) &&
        !TimeTrackingEntryAllocation.exists?(pay_period_id: @period.id, employee_id: item.employee_id) &&
        @allocations.values.flatten.none? { |row| row.employee_id == item.employee_id }
    end

    def salaried_everywhere?(item)
      recorded = PayrollCalculationContext.employee_value(item.calculation_context_snapshot, :employment_type)
      item.employment_type == "salary" && item.employee.employment_type == "salary" &&
        item.employee.payroll_compensation_on(@period.end_date).employment_type == "salary" &&
        (recorded == "salary" || item.calculation_context_snapshot.blank?)
    end

    def no_billed_worked_time?(item)
      earnings = item.payroll_item_earnings.to_a
      (item.timekeeping_source.blank? || item.timekeeping_source == "schedule") &&
        %i[overtime_hours holiday_hours pto_hours].all? { |field| !item[field].nil? && item[field].to_d.zero? } &&
        item.salary_overtime_pay.to_d.zero? && item.wage_rate_hours.blank? &&
        earnings.any? && earnings.all? { |row| SALARY_EARNING_CATEGORIES.include?(row.category) && row.hours.nil? }
    end

    def unmatched_lines(source)
      source.fetch("adjustments").map.with_index do |row, index|
        { line: index + 1, kind: row.fetch("source_kind"), regular: row.fetch("regular_hours").to_d.to_s("F"),
          overtime: row.fetch("overtime_hours").to_d.to_s("F") }
      end
    end
  end
end
