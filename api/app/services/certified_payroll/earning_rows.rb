# frozen_string_literal: true

module CertifiedPayroll
  # Certified lines as PayrollItemEarning rows (docs/certified-payroll/
  # CALCULATION_DESIGN.md §4.1, §11.5): one `regular` row per project,
  # classification and basic rate, paying straight time on every hour worked;
  # one `overtime` row per project, classification and premium rate, paying
  # only the half-time premium on the overtime hours ("<label> OT premium");
  # and one `prevailing_wage_cash_fringe` row per project, classification and
  # cash fringe rate. Amounts are sums of allocated cents. The fringe row's
  # hours are the units it was paid on, not hours worked.
  #
  # Labels come from the frozen project code and classification name. Within a
  # category: the base label when unique; " @ <rate>" on every group sharing a
  # base label; " [P<project>-C<classification>]" on groups that still share
  # one; and the same suffix on any certified label equal to another earning
  # row's label on the paycheck (QuickBooks-style reports group by label).
  module EarningRows
    FRINGE_CATEGORY = "prevailing_wage_cash_fringe"
    OVERTIME_CATEGORY = "overtime"
    Row = Struct.new(:category, :base_label, :label, :hours, :rate, :amount, :project_id, :classification_id, keyword_init: true)

    module_function

    # lines: CertifiedPayroll::Line or PayrollItemCertifiedLine, in line order.
    # other_labels: labels of the paycheck's other earning rows.
    def build(lines, other_labels: [])
      rows = group(lines, "regular", :applied_basic_rate, :st_basic_amount) +
        group(lines.select { |line| line.overtime_hours.to_d.positive? }, OVERTIME_CATEGORY, :ot_premium_rate, :ot_premium_amount,
          suffix: " OT premium", hours_field: :overtime_hours) +
        group(lines.select { |line| line.applied_cash_fringe_rate.to_d.positive? }, FRINGE_CATEGORY,
          :applied_cash_fringe_rate, :cash_fringe_amount, suffix: " cash fringe")
      label!(rows, other_labels)
      rows
    end

    def rate_text(rate)
      text = format("%.4f", rate.to_d)
      text.sub(/0{1,2}\z/, "")
    end

    def group(lines, category, rate_field, amount_field, suffix: "", hours_field: :hours_worked)
      lines.group_by { |line| [ line.project_id, line.classification_id, line.public_send(rate_field).to_d ] }.filter_map do |(project_id, classification_id, rate), members|
        amount = members.sum(BigDecimal("0")) { |line| line.public_send(amount_field).to_d }
        next if amount.zero? && category != "regular"

        hours = members.sum(BigDecimal("0")) { |line| line.public_send(hours_field).to_d }.round(2, BigDecimal::ROUND_HALF_UP)
        Row.new(category: category, base_label: base_label(members.first) + suffix, hours: hours, rate: rate, amount: amount,
          project_id: project_id, classification_id: classification_id)
      end
    end

    def base_label(line)
      if line.project_id
        "#{line.project_code} #{line.classification_name}"
      elsif line.classification_name.present?
        "Private work – #{line.classification_name}"
      else
        "Private work"
      end
    end

    def label!(rows, other_labels)
      rows.group_by(&:category).each_value do |same|
        same.each { |row| row.label = row.base_label }
        same.group_by(&:base_label).each_value do |shared|
          next if shared.size == 1

          shared.each { |row| row.label = "#{row.base_label} @ #{rate_text(row.rate)}" }
        end
        same.group_by(&:label).each_value do |shared|
          next if shared.size == 1

          shared.each { |row| row.label = "#{row.label}#{id_suffix(row)}" }
        end
      end
      taken = other_labels.map(&:to_s)
      rows.each do |row|
        clash = taken.include?(row.label) || rows.any? { |other| !other.equal?(row) && other.label == row.label }
        row.label = "#{row.label}#{id_suffix(row)}" if clash && !row.label.end_with?(id_suffix(row))
      end
    end

    def id_suffix(row)
      " [P#{row.project_id || 0}-C#{row.classification_id || 0}]"
    end
  end
end
