# frozen_string_literal: true

module CertifiedPayroll
  # Corrections of a certified paycheck (docs/certified-payroll/
  # CALCULATION_DESIGN.md §3.5). Until CP-1.8b defines the certified
  # correction paths, a correction that changes a certified input (regular or
  # overtime hours, the pay rate, or the regular and overtime parts of the rate
  # buckets) is refused. "Changes" means the submitted value differs from the
  # original, so a full-form echo of unchanged hours passes.
  #
  # CP-1.3b (§11.10, P1-1): a paycheck with certified overtime also refuses a
  # change to its regular-rate additions (bonus, custom earnings and the other
  # RegularRateAdditions sources). A correction reuses the frozen premium, so
  # the addition would never reach the regular rate (29 CFR 778.209). Void and
  # a correction run recalculate it. Ordinary paychecks never get here.
  module CorrectionInputs
    # The correction inputs that can change RegularRateAdditions.
    ADDITION_INPUTS = %i[bonus custom_earnings service_charge_wages payroll_adjustments custom_columns_data].freeze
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
      raise error_class, additions_message(item) if overtime?(item) && additions_changed?(item, inputs)
    end

    def overtime?(item)
      PayrollItemCertifiedLine.where(payroll_item_id: item.id).where("overtime_hours > 0").exists?
    end

    # The regular-rate additions the corrected paycheck would carry differ
    # from the original's.
    def additions_changed?(item, inputs)
      submitted = inputs.slice(*ADDITION_INPUTS)
      return false if submitted.empty?

      probe = item.dup
      submitted.each { |field, value| probe.public_send("#{field}=", value) if probe.respond_to?("#{field}=") }
      additions(probe) != additions(item)
    end

    def additions(item)
      RegularRateAdditions.components(item).sort_by { |source, amount| [ source, amount ] }
    end

    # One workweek: void and a correction run recalculate the premium with the
    # addition (proven in overtime_money_review_spec). More than one workweek:
    # the correction run holds the whole pay period and G5 blocks it (P1-3), so
    # there is no route yet and the message says so before anyone voids
    # (round 2, fix 4; issue #1404).
    def additions_message(item)
      run = PayPeriod.find(item.pay_period_id)
      name = Employee.find(item.employee_id).full_name
      if PayrollItemCertifiedLine.where(payroll_item_id: item.id).distinct.count(:workweek_started_on) > 1
        return "#{name}'s certified paycheck on the #{OvertimeWeek.run_label(run)} payroll covers more than one workweek and has " \
          "overtime, so a bonus or other addition can't be added to it yet: certified overtime can't tell which week it was earned " \
          "in. Don't void the payroll for this, because a correction run would be blocked too. Contact Cornerstone support to pay " \
          "the addition."
      end

      "#{name}'s certified paycheck on the #{OvertimeWeek.run_label(run)} payroll has overtime, " \
        "so changing its bonus or other additions changes the overtime premium. Void the payroll and pay it again on a correction run instead."
    end

    # The inputs with an accepted bucket echo taken out, so a correction keeps
    # the original bucket objects exactly as saved and never re-runs them
    # through PayrollItem#wage_rate_hours=, which drops unlabelled buckets
    # (review round 2, GPT 1). Call after refuse_changed!.
    def without_bucket_echo(item, inputs)
      return inputs unless certified?(item)

      inputs = inputs.except(:wage_rate_hours)
      columns = inputs[:custom_columns_data]
      return inputs unless columns.is_a?(Hash) && columns.stringify_keys.key?("wage_rate_hours")

      inputs.merge(custom_columns_data: columns.stringify_keys.except("wage_rate_hours"))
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

    # Every bucket, empty ones included, as [identity, label, rate, regular,
    # overtime, holiday, pto]. Adding or removing any bucket, or changing its
    # label, is a change: it can move leave between scalar and bucketed pay
    # (review round 2, GPT 1).
    def bucket_rows(list)
      Array(list).map do |entry|
        entry = entry.to_h.stringify_keys
        identity = [ entry["employee_wage_rate_id"].presence&.to_s, entry["source_bucket_key"].presence&.to_s ].join("/")
        [ identity, entry["label"].to_s.strip, decimal(entry["rate"]),
          *%w[regular_hours overtime_hours holiday_hours pto_hours].map { |key| decimal(entry[key]) } ]
      end.sort_by { |row| row.map(&:to_s) }
    end

    # The buckets' set, identities, labels, rates or worked hours changed.
    def buckets_changed?(item, buckets)
      return false if buckets.equal?(OMITTED)

      worked = ->(rows) { rows.map { |row| row.first(5) } }
      worked.call(bucket_rows(buckets)) != worked.call(bucket_rows(item.wage_rate_hours))
    end

    # Anything else in the buckets changed: after buckets_changed?, that's
    # holiday or PTO hours.
    def leave_in_buckets_changed?(item, buckets)
      return false if buckets.equal?(OMITTED)

      bucket_rows(buckets) != bucket_rows(item.wage_rate_hours)
    end

    def decimal(value)
      BigDecimal(value.to_s.presence || "0", exception: false) || BigDecimal("0")
    end
  end
end
