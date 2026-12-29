# frozen_string_literal: true

# The client form sends, with every extra-hours row, the rate it shows beside
# it (shown_rate); the server refuses a row without one. Specs that post
# client rows add it the way the form does: the person's rate in force on the
# period end date, for the job chosen or the regular pay rate. A row that
# already says shown_rate (or is skipped) is left as it is.
module ShownRateHelpers
  def with_shown_rates(rows, end_date:)
    rows.map do |row|
      row = row.to_h.stringify_keys
      next row unless row["kind"] == "extra_hours" && !row.key?("shown_rate") && !ActiveModel::Type::Boolean.new.cast(row["skipped"])

      employee = Employee.find_by(id: row["employee_id"])
      rate = if row["employee_wage_rate_id"].present?
        employee&.wage_rates_on(end_date)&.find { |candidate| candidate.id == row["employee_wage_rate_id"].to_i }&.rate
      else
        PayrollSubmissions::RegularPayRate.for(employee, end_date)&.rate
      end
      rate ? row.merge("shown_rate" => rate.to_d.to_s("F")) : row
    end
  end
end

RSpec.configure { |config| config.include ShownRateHelpers }
