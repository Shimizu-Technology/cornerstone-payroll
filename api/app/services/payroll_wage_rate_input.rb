# frozen_string_literal: true

# Correction drafts retain the earned rate snapshot while accepting new hours.
# An inactive or deleted profile rate is usable only when the source used it.
class PayrollWageRateInput
  RATE_ATTRIBUTES = %w[rate label is_primary active].freeze
  HOUR_ATTRIBUTES = %w[regular_hours overtime_hours holiday_hours pto_hours].freeze

  def self.unpriced_legacy_hours?(item)
    item.wage_rate_hours.any? do |entry|
      entry["employee_wage_rate_id"].blank? && entry.values_at(*HOUR_ATTRIBUTES).any?(&:nonzero?)
    end
  end

  def self.prepare_for_recalculation!(item, period)
    return unless period.status.in?(PayrollCompensationImpact::OPEN_STATUSES)
    return if period.correction_run? || !PayrollCompensationImpact.recalculation_required?(item)
    return unless PayrollCompensationImpact.applies_to?(item)
    return unless item.employee.payroll_compensation_on(period.end_date).hourly_pay_basis?

    reprice_legacy_hours!(item)
  end

  def self.reprice_legacy_hours!(item)
    legacy, linked = item.wage_rate_hours.partition { |entry| entry["employee_wage_rate_id"].blank? }
    return if legacy.empty?

    # The worksheet cannot edit hidden legacy jobs. Use the same default
    # rate as a worksheet row with no job selected.
    date = item.pay_period.end_date
    primary = item.employee.primary_wage_rate_on(date)
    totals = HOUR_ATTRIBUTES.index_with { |key| legacy.sum { |entry| entry.fetch(key) } }
    if primary && totals.values.any?(&:nonzero?)
      bucket = linked.find { |entry| entry["employee_wage_rate_id"].to_s == primary.id.to_s }
      unless bucket
        bucket = primary.attributes.slice(*RATE_ATTRIBUTES).merge("employee_wage_rate_id" => primary.id)
        linked << bucket
      end
      totals.each { |key, hours| bucket[key] = bucket[key].to_f + hours }
    elsif !primary && linked.empty?
      item.hours_worked, item.overtime_hours, item.holiday_hours, item.pto_hours = totals.values
    end

    if linked.empty?
      item.clear_wage_rate_hours!
      item.pay_rate = item.employee.default_payroll_rate_on(date)
    else
      item.wage_rate_hours = linked
      reprice_saved!(item)
    end
  end

  def self.reprice_saved!(payroll_item)
    return if payroll_item.timekeeping_source == "correction_reference"
    return if source_locked?(payroll_item)

    entries = normalize(payroll_item: payroll_item, entries: payroll_item.wage_rate_hours)
    payroll_item.wage_rate_hours = entries
    return if keeps_applied_pay_rate?(payroll_item)

    primary = entries.find { |entry| entry["is_primary"] } || entries.first
    payroll_item.pay_rate = primary["rate"] if primary
  end

  # Payroll time set this paycheck's rate when it applied the buckets (the
  # worker's default rate, which approval compares), so a save keeps it even
  # when no worked bucket is the primary rate.
  def self.keeps_applied_pay_rate?(payroll_item)
    payroll_item.hours_source_key == Timekeeping::NativePayApply::SOURCE_KEY && payroll_item.wage_rate_hours.any?
  end

  def self.source_locked?(item)
    item.import_source.to_s.start_with?("time_tracking:") && item.time_tracking_entry_allocations.any?
  end

  def self.normalize(payroll_item:, entries:)
    employee = payroll_item.employee
    correction_source = payroll_item.timekeeping_source == "correction_reference" &&
      (payroll_item.pay_period.source_pay_period_id.present? || payroll_item.pay_period.correction_run?)
    source_item = if payroll_item.timekeeping_source == "correction_reference"
      source = payroll_item.pay_period.source_pay_period
      if source&.company_id == payroll_item.company_id
        source.payroll_items.find_by(employee_id: employee.id, company_id: payroll_item.company_id)
      end
    end
    imported_source = source_locked?(payroll_item)
    rated_jobs = employee.wage_rates_on(payroll_item.pay_period.end_date).index_by { |row| row.id.to_s }
    saved_entries = imported_source ? payroll_item.wage_rate_hours : Array(source_item&.wage_rate_hours)
    native_saved = native_exact_entries(payroll_item)
    # Payroll time priced these hours by rate bucket, so every bucket, leave
    # included, must name one of the worker's own rates: a bucket without one
    # would be priced at a rate the request chose.
    if native_saved && Array(entries).any? { |raw| bucket_rate_id(raw).blank? }
      raise ArgumentError, "Enter holiday or PTO hours against one of this worker's pay rates."
    end
    normalized = Array(entries).map do |raw|
      data = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
      raise ArgumentError, "Wage-rate hours must contain objects" unless data.is_a?(Hash)
      data = data.stringify_keys
      id = data["employee_wage_rate_id"]
      if id.blank?
        # Legacy buckets remain editable outside an explicitly sourced correction.
        next data unless correction_source
        matches = saved_entries.select { |entry| data["label"].present? && entry["label"] == data["label"] }
        unless matches.one? && matches.first["employee_wage_rate_id"].blank?
          raise ArgumentError, "Retain one identifiable original legacy wage-rate bucket; do not remove original wage-rate IDs"
        end
        saved = matches.first
        requested_rate = BigDecimal(data["rate"].to_s)
        original_rate = saved["rate"].to_d
        unless requested_rate.finite? && original_rate.finite? && original_rate.positive? && requested_rate == original_rate
          raise ArgumentError, "Retain this payroll's saved original wage rates; a rate change requires a reviewed wage-rate correction"
        end
        next data.merge(saved.slice("employee_wage_rate_id", "rate", "label", "is_primary", "active"))
      end
      raise ArgumentError, "Wage-rate ID is invalid" unless id.to_s.match?(/\A[1-9]\d*\z/)
      saved = saved_entries.find do |entry|
        entry["employee_wage_rate_id"].to_s == id.to_s &&
          (!imported_source || entry["source_bucket_key"].to_s == data["source_bucket_key"].to_s)
      end
      rate = rated_jobs[id.to_s]
      unless saved || rate
        unless employee.employee_wage_rates.exists?(id: id)
          raise ArgumentError, "Wage rate does not belong to this employee"
        end
        raise ArgumentError, "Inactive wage rate was not part of this payroll's original rate snapshot"
      end
      if saved && BigDecimal(data["rate"].to_s) != saved["rate"].to_d
        raise ArgumentError, "Retain this payroll's saved original wage rates; a rate change requires a reviewed wage-rate correction"
      end
      if saved
        data.merge(saved.slice(*RATE_ATTRIBUTES, "source_bucket_key", "source_lines"))
      else
        data.merge(rate.attributes.slice(*RATE_ATTRIBUTES))
      end
    end
    return normalized unless native_saved

    native = payroll_item.hours_source_key == Timekeeping::NativePayApply::SOURCE_KEY
    keep_native_exact_pay(normalized, native_saved,
      refusal: native ? Timekeeping::NativePayApply::REPLACEMENT_HOLD : Timekeeping::NativeExactPay::CHANGED)
  end

  def self.bucket_rate_id(raw)
    data = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
    data.is_a?(Hash) ? data.stringify_keys["employee_wage_rate_id"] : nil
  end

  # The trusted worked buckets a save must keep, from
  # Timekeeping::NativeExactPay.trusted_source: a Payroll time paycheck's own,
  # or for a correction copy, those of the Payroll time paycheck it descends
  # from (never the copy's, which a request can't set). Nil for ordinary pay;
  # raises when the source can't be trusted.
  def self.native_exact_entries(payroll_item)
    Timekeeping::NativeExactPay.trusted_source(payroll_item)
  end

  # Saving such a paycheck again (unchanged hours, or holiday and PTO only)
  # keeps each bucket's exact pay and the rate it was computed at, so it still
  # pays the weighted overtime; NativeExactPay holds it if the rate moved.
  # The submitted worked buckets must be the source's one to one: none left
  # out, none repeated and none added. Changed worked hours are refused too:
  # Payroll time hours change only by applying Payroll time, and a correction
  # can't reprice weighted overtime. A holiday or PTO bucket at a rate the
  # source didn't work has no worked pay, so it carries zero cents at its own
  # saved rate, as NativePayApply#carry_saved_leave! records it.
  def self.keep_native_exact_pay(entries, source, refusal:)
    worked = ->(row) { [ row["employee_wage_rate_id"].to_s, *row.values_at("regular_hours", "overtime_hours").map { |hours| BigDecimal(hours.to_s).round(2) } ] }
    relevant = Timekeeping::NativeExactPay.relevant_entries(entries, source)
    raise ArgumentError, refusal unless relevant.map(&worked).sort == source.map(&worked).sort

    saved_by_id = source.index_by { |entry| entry["employee_wage_rate_id"].to_s }
    entries.map do |entry|
      unless relevant.any? { |row| row.equal?(entry) }
        entry = entry.except(*Timekeeping::NativeExactPay::KEYS, "exact_rate")
        next entry unless Timekeeping::NativeExactPay.leave_only?(entry)

        next entry.merge(Timekeeping::NativeExactPay::KEYS.index_with { "0.0" }, "exact_rate" => BigDecimal(entry["rate"].to_s).to_s("F"))
      end

      entry.merge(saved_by_id.fetch(entry["employee_wage_rate_id"].to_s).slice(*Timekeeping::NativeExactPay::KEYS, "exact_rate"))
    end
  end

  # A scalar holiday or PTO edit can't land on a Payroll time paycheck priced
  # by rate bucket: the buckets' own leave hours are what it pays. Sent with
  # the buckets, each scalar total must be that of the buckets as they will be
  # saved (normalized, which raises for a bucket it refuses), or the save
  # would keep one and calculation the other. The worksheet row and Calculate
  # Payroll both check here before changing the paycheck.
  def self.scalar_leave_edit_problem(payroll_item, changed_fields, allocations:, requested: {})
    return if native_exact_entries(payroll_item).nil?

    if allocations.present?
      entries = normalize(payroll_item: payroll_item, entries: allocations)
      mismatched = requested.any? do |field, value|
        value.to_d.round(2) != entries.sum { |entry| entry[field.to_s].to_d }.round(2)
      end
      return unless mismatched

      return "These holiday or PTO hours don't match the hours entered against this worker's pay rates. Enter holiday " \
        "or PTO hours against one of their rates."
    end
    return unless changed_fields.intersect?(%w[holiday_hours pto_hours])

    "This worker's Payroll time is paid by pay rate. Enter holiday or PTO hours against one of their rates."
  end
end
