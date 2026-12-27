# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmployeeProfiles::TaxFormsDue do
  # IRS Instructions for Forms W-2 and W-3 (2026): furnish by February 1, 2027,
  # since January 31, 2027 is a Sunday. The 1099-NEC has the same rule.
  it "gives the 2026 forms' date, moved off Sunday, January 31, 2027" do
    expect(described_class.for(Date.new(2026, 12, 27))).to eq(tax_year: 2026, due_on: "2027-02-01")
    expect(described_class.for(Date.new(2027, 1, 31))).to eq(tax_year: 2026, due_on: "2027-02-01")
    expect(described_class.for(Date.new(2027, 2, 1))).to eq(tax_year: 2026, due_on: "2027-02-01")
  end

  it "turns to the next year once the date has passed" do
    expect(described_class.for(Date.new(2027, 2, 2))).to eq(tax_year: 2027, due_on: "2028-01-31")
  end

  it "uses the year-end checklist's own date, so the two never disagree" do
    expect(described_class.for(Date.new(2026, 1, 10))).to eq(tax_year: 2025, due_on: YearEnd::FilingProgress.due_date(2025).iso8601)
    expect(YearEnd::FilingProgress.due_date(2025)).to eq(Date.new(2026, 2, 2))
  end
end
