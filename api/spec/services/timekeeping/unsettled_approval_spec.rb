# frozen_string_literal: true

require "rails_helper"

# The rule the server uses to refuse an approval, run against the same cases as
# the page's hasUnsettledLongBreak (web/src/pages/timekeeping-review/review-formatters.test.ts).
RSpec.describe "Timekeeping::ShiftReview.unsettled_long_break_ids" do
  contract = JSON.parse(Rails.root.join("../docs/contracts/fixtures/unsettled_long_break.v1.json").read)

  it "reads version 1 of the shared cases" do
    expect(contract["version"]).to eq(1)
    expect(contract["cases"].size).to be >= 10
  end

  contract.fetch("cases").each do |row|
    it row.fetch("name") do
      expect(Timekeeping::ShiftReview.unsettled_long_break_ids(row.fetch("shift"))).to eq(row.fetch("unsettled_break_ids"))
    end
  end
end
