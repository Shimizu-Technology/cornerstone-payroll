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

    OMITTED = Object.new.freeze

    # The submitted buckets, OMITTED when the correction doesn't send them.
    # An explicit nil or empty list is a submission of no buckets, so it's
    # compared like any other (review round 1, GPT 5).
    def submitted_buckets(inputs)
      return Array(inputs[:wage_rate_hours]) if inputs.key?(:wage_rate_hours)

      columns = inputs[:custom_columns_data]
      return OMITTED unless columns.is_a?(Hash)

      columns = columns.stringify_keys
      columns.key?("wage_rate_hours") ? Array(columns["wage_rate_hours"]) : OMITTED
    end

    # Each bucket by identity with its rate and hours, leaving out empty ones.
    def normalized_buckets(list)
      Array(list).filter_map do |entry|
        entry = entry.to_h.stringify_keys
        hours = %w[regular_hours overtime_hours holiday_hours pto_hours].map { |key| decimal(entry[key]) }
        next if hours.all?(&:zero?)

        [ (entry["employee_wage_rate_id"].presence || entry["source_bucket_key"].presence || entry["label"]).to_s, decimal(entry["rate"]), *hours ]
      end.sort
    end

    # Worked hours or rates in the buckets changed. Identities and rates are
    # compared too, so a bucket can't be repriced or dropped through a correction.
    def buckets_changed?(item, buckets)
      return false if buckets.equal?(OMITTED)

      submitted = normalized_buckets(buckets)
      original = normalized_buckets(item.wage_rate_hours)
      worked = ->(rows) { rows.map { |identity, rate, regular, overtime, _holiday, _pto| [ identity, rate, regular, overtime ] } }
      worked.call(submitted) != worked.call(original) || submitted.map(&:first) != original.map(&:first)
    end

    def leave_in_buckets_changed?(item, buckets)
      return false if buckets.equal?(OMITTED)

      leave = ->(rows) { rows.map { |identity, rate, _regular, _overtime, holiday, pto| [ identity, rate, holiday, pto ] } }
      leave.call(normalized_buckets(buckets)) != leave.call(normalized_buckets(item.wage_rate_hours))
    end

    def decimal(value)
      BigDecimal(value.to_s.presence || "0", exception: false) || BigDecimal("0")
    end
  end
end
