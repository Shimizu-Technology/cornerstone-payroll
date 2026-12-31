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

  describe "high but possible hours ask for a confirmation (the page's highHoursMessage)" do
    contract.fetch("questions").each do |row|
      it row.fetch("name") do
        expect(described_class.question(row.fetch("hours"), row.fetch("already"), row.fetch("start_date"), row.fetch("end_date")))
          .to eq(row.fetch("question"))
      end
    end
  end

  describe "hours typed as text are refused, never read as 0 or as 400" do
    contract.fetch("hours_text").each do |row|
      it row.fetch("name") do
        expect(described_class.not_a_number_message("regular" => row.fetch("hours_text"))).to eq(row.fetch("message"))
        expect(described_class.not_a_number_message("wage_rates" => [ { "regular_hours" => row.fetch("hours_text") } ])).to eq(row.fetch("message"))
      end
    end
  end

  describe "a confirmation covers the same hours, to the hundredth, job by job in any order (the page's worksheetHoursKey)" do
    contract.fetch("confirmations").each do |row|
      it row.fetch("name") do
        expect(described_class.confirmed?(row.fetch("confirmed"), row.fetch("sent"))).to be(row.fetch("covers"))
      end
    end
  end

  describe ".confirmed?" do
    let(:confirmed) { { "regular" => 200, "overtime" => 6, "wage_rates" => [ { "employee_wage_rate_id" => 1, "regular_hours" => 120, "overtime_hours" => 6 }, { "employee_wage_rate_id" => 2, "regular_hours" => 80 } ] } }

    it "covers exactly the confirmed hours, however they are written" do
      sent = { regular: "200.0", overtime: "6", holiday: "", wage_rates: [ { employee_wage_rate_id: "1", regular_hours: "120", overtime_hours: 6, holiday_hours: 0 }, { employee_wage_rate_id: 2, regular_hours: 80.0 } ] }
      expect(described_class.confirmed?(confirmed, sent)).to be(true)
    end

    it "does not cover another split of the same total, or another job's hours" do
      expect(described_class.confirmed?(confirmed, confirmed.merge("regular" => 199, "overtime" => 7))).to be(false)
      moved = confirmed.merge("wage_rates" => [ { "employee_wage_rate_id" => 1, "regular_hours" => 80, "overtime_hours" => 6 }, { "employee_wage_rate_id" => 2, "regular_hours" => 120 } ])
      expect(described_class.confirmed?(confirmed, moved)).to be(false)
      expect(described_class.confirmed?(nil, confirmed)).to be(false)
    end

    it "answers for the client's paid time off only when it names it" do
      expect(described_class.confirmed?(confirmed, confirmed, time_off: 8.to_d)).to be(false)
      expect(described_class.confirmed?(confirmed.merge("time_off" => "4"), confirmed, time_off: 8.to_d)).to be(false)
      expect(described_class.confirmed?(confirmed.merge("time_off" => 8), confirmed, time_off: 8.to_d)).to be(true)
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
