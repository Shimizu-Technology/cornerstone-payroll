# frozen_string_literal: true

module CertifiedPayroll
  # Corrections of a certified paycheck (docs/certified-payroll/
  # CALCULATION_DESIGN.md §3.5). Until CP-1.8b defines the certified
  # correction paths, a correction that changes a certified input (regular or
  # overtime hours, the pay rate, or the regular and overtime parts of the rate
  # buckets) is refused. "Changes" means the submitted value differs from the
  # original, so a full-form echo of unchanged hours passes.
  module CorrectionInputs
    MESSAGE = "Certified hours and rates are corrected by entering the changed hours on a correction run."
    LEAVE_IN_BUCKETS = "Holiday and PTO hours on this paycheck are in rate buckets; correct them on a correction run."

    module_function

    def certified?(item)
      item.present? && (item.certified_calculated_at.present? || PayrollItemCertifiedLine.where(payroll_item_id: item.id).exists?)
    end

    # inputs: corrected values by field (symbol keys). Buckets arrive either as
    # :wage_rate_hours or inside :custom_columns_data.
    def changed?(item, inputs)
      scalar = { hours_worked: item.hours_worked, overtime_hours: item.overtime_hours, pay_rate: item.pay_rate }.any? do |field, value|
        inputs.key?(field) && decimal(inputs[field]) != decimal(value)
      end
      scalar || buckets_changed?(item, submitted_buckets(inputs))
    end

    def leave_changed_in_buckets?(item, inputs)
      return false if item.wage_rate_hours.blank?

      %i[holiday_hours pto_hours].any? { |field| inputs.key?(field) && decimal(inputs[field]) != decimal(item.public_send(field)) } ||
        leave_in_buckets_changed?(item, submitted_buckets(inputs))
    end

    def refuse_changed!(item, inputs, error_class)
      return unless certified?(item)
      raise error_class, MESSAGE if changed?(item, inputs)
      raise error_class, LEAVE_IN_BUCKETS if leave_changed_in_buckets?(item, inputs)
    end

    def submitted_buckets(inputs)
      return inputs[:wage_rate_hours] if inputs.key?(:wage_rate_hours)

      columns = inputs[:custom_columns_data]
      return unless columns.is_a?(Hash)

      columns = columns.stringify_keys
      columns["wage_rate_hours"] if columns.key?("wage_rate_hours")
    end

    def buckets_changed?(item, buckets)
      return false if buckets.nil?

      worked = ->(list) { PayrollItem.certified_worked_hours(0, 0, { "wage_rate_hours" => Array(list).map { |entry| entry.to_h.stringify_keys } }).last }
      worked.call(buckets) != worked.call(item.wage_rate_hours)
    end

    def leave_in_buckets_changed?(item, buckets)
      return false if buckets.nil?

      leave = lambda do |list|
        Array(list).map(&:to_h).map(&:stringify_keys).map do |entry|
          [ (entry["employee_wage_rate_id"].presence || entry["source_bucket_key"].presence || entry["label"]).to_s,
            decimal(entry["holiday_hours"]), decimal(entry["pto_hours"]) ]
        end.reject { |_, holiday, pto| holiday.zero? && pto.zero? }.sort
      end
      leave.call(buckets) != leave.call(item.wage_rate_hours)
    end

    def decimal(value)
      BigDecimal(value.to_s.presence || "0", exception: false) || BigDecimal("0")
    end
  end
end
