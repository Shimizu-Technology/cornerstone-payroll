# frozen_string_literal: true

require "rails_helper"

# The server's hours limit, run against the same cases as the page's
# tooManyHoursMessage (web/src/lib/periodHours.test.ts).
RSpec.describe PayrollHoursLimit do
  contract = JSON.parse(Rails.root.join("../docs/contracts/fixtures/period_hours_limit.v1.json").read)

  it "reads version 1 of the shared cases" do
    expect(contract["version"]).to eq(1)
    expect(contract["cases"].size).to be >= 20
  end

  contract.fetch("cases").each do |row|
    it row.fetch("name") do
      expect(described_class.message(row.fetch("hours"), row.fetch("already"), row.fetch("start_date"), row.fetch("end_date")))
        .to eq(row.fetch("message"))
    end
  end

  it "takes the period's own dates and adds up rate entries" do
    entries = [ { "regular_hours" => 9000, "overtime_hours" => 80 }, { regular_hours: "0.5" } ]
    expect(described_class.across_entries(entries)).to eq(
      "hours_worked" => BigDecimal("9000.5"), "overtime_hours" => BigDecimal("80"), "holiday_hours" => 0, "pto_hours" => 0
    )
    expect(described_class.message(described_class.across_entries(entries), nil, Date.new(2026, 12, 14), Date.new(2026, 12, 27)))
      .to eq("9,080.5 hours is too many for one paycheck. Check the regular, overtime and holiday hours.")
  end
end
