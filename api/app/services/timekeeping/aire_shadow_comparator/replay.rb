# frozen_string_literal: true

module Timekeeping
  class AireShadowComparator
    # Reprice an unsaved copy using the historical calculation path. The
    # calculator clears its earnings and deductions, so never pass a saved item.
    class Replay
      MONEY = %i[gross_pay total_deductions withholding_tax additional_withholding social_security_tax
        medicare_tax additional_medicare_tax employer_social_security_tax employer_medicare_tax
        employer_retirement_match employer_roth_retirement_match retirement_payment roth_retirement_payment
        loan_payment insurance_payment net_pay].freeze
      HOURS = %i[hours_worked overtime_hours holiday_hours pto_hours].freeze
      RATE_FIELDS = %w[regular_hours overtime_hours holiday_hours pto_hours rate].freeze

      def initialize(report, worker, item)
        @report = report
        @worker = worker
        @item = item
      end

      def call(buckets)
        context = @item.calculation_context_snapshot
        unless PayrollCalculationContext.valid_for_correction?(context) &&
            context.dig("employee", "employment_type") == @item.employment_type
          @report.record(@worker, "calculation_snapshot_missing", false)
          return
        end

        copy = @item.dup
        copy.pay_period = @item.pay_period
        copy.employee = @item.employee
        @item.payroll_item_field_entries.each { |entry| copy.payroll_item_field_entries << entry.dup }
        copy.custom_columns_data = copy.custom_columns_data.to_h.merge("wage_rate_hours" => buckets)
        copy.hours_worked = buckets.sum { |row| row.fetch("regular_hours") }
        copy.overtime_hours = buckets.sum { |row| row.fetch("overtime_hours") }
        PayrollCalculator.for(copy.employee, copy, calculation_context: context).calculate

        compare_fields("hours", HOURS, copy)
        compare_fields("money", MONEY, copy)
        compare_lines(copy.payroll_item_earnings, @item.payroll_item_earnings, :earning)
        compare_lines(copy.payroll_item_deductions, @item.payroll_item_deductions, :deduction)
        reconcile_cents(copy)
        copy.net_pay
      end

      # Keep leave in its original rate bucket. Replacing REG/OT must never
      # silently move holiday or PTO to the primary rate.
      def self.buckets(item)
        item.custom_columns_data.to_h.fetch("wage_rate_hours", []).map do |row|
          row.merge(RATE_FIELDS.index_with { |key| BigDecimal(row.fetch(key, 0).to_s) })
        end
      end

      def self.replace_work(bucket, lines)
        bucket.merge("regular_hours" => lines.sum(0.to_d) { |row| row.fetch(:hours) - row.fetch(:ot) },
          "overtime_hours" => lines.sum(0.to_d) { |row| row.fetch(:ot) })
      end

      private

      # Independently check the engine's saved cents with no binary arithmetic.
      def reconcile_cents(copy)
        earnings = copy.payroll_item_earnings
        other, taxable = earnings.partition { |row| PayrollEarningsRounding::NON_TAXABLE_CATEGORIES.include?(row.category) }
        earnings.each_with_index do |row, index|
          next unless row.hours && row.rate

          @report.compare(@worker, "line_amount", { amount: (row.hours * row.rate).round(2, :half_up) },
            { amount: row.amount }, line: index + 1)
        end
        gross = taxable.sum(0.to_d, &:amount)
        net = gross + other.sum(0.to_d, &:amount) - copy.total_deductions
        @report.compare(@worker, "earnings_totals", { gross: gross, net: net },
          { gross: @item.gross_pay, net: @item.net_pay })
      end

      def compare_fields(code, fields, copy)
        @report.compare(@worker, code, fields.index_with { |key| copy.public_send(key).to_d },
          fields.index_with { |key| @item.public_send(key).to_d })
      end

      def compare_lines(expected, actual, type)
        earning = type == :earning
        identity = ->(row) { [ row.category, earning ? row.label : row.deduction_type_id ] }
        shadow = expected.group_by(&identity)
        saved = actual.group_by(&identity)
        categories = earning ? PayrollItemEarning::CATEGORIES : PayrollItemDeduction::CATEGORIES
        keys = (shadow.keys | saved.keys).sort
        keys.each_with_index do |key, index|
          kind = categories.include?(key.first) ? key.first : "unknown"
          rows = [ shadow[key], saved[key] ].map do |group|
            next unless group

            row = group.sole
            earning ? { amount: row.amount, hours: row.hours, rate: row.rate } : { amount: row.amount }
          end
          @report.compare(@worker, type.to_s, *rows, category: kind, line: index + 1)
        end
      end
    end
  end
end
