# frozen_string_literal: true

require "rails_helper"

RSpec.describe FederalDepositScheduleResolver do
  let(:company) { create(:company) }
  let(:q4) { Date.new(2026, 10, 1)..Date.new(2026, 12, 31) }

  def resolve(current:, line12:, liabilities: {}, previous: nil, previous_liabilities: {}, range: q4)
    described_class.new(
      determination: current, previous_determination: previous, quarter_range: range,
      liabilities: liabilities, previous_liabilities: previous_liabilities, line12: line12
    ).call
  end

  it "keeps missing or incomplete evidence unconfirmed instead of assuming zeroes" do
    incomplete = create(:federal_deposit_schedule_determination, company: company, lookback_quarters: {})
    [ nil, incomplete ].each do |record|
      expect(resolve(current: record, line12: 2_500)).to include(confirmed: false, suggested_schedule: nil, line16_box: nil)
    end
  end

  it "distinguishes a filed lookback of $50,000 from $50,000.01" do
    record = create(:federal_deposit_schedule_determination, :reviewed, company: company)
    expect(resolve(current: record, line12: 2_500)).to include(confirmed: true, line16_box: 2)
    first = record.lookback_quarters.values.first
    first["line12"] = "50000.01"
    record.save!
    expect(resolve(current: record, line12: 2_500)).to include(line16_box: 3)
  end

  it "uses the second preceding calendar year for Form 944 and supports filed line 9" do
    record = create(:federal_deposit_schedule_determination, :reviewed, company: company, basis: "form_944",
      basis_source: "Synthetic Form 944 for 2024", lookback_quarters: {}, form_944_line9: 51_000)
    expect(resolve(current: record, line12: 2_500)).to include(line16_box: 3)
    expect(FederalDepositScheduleDetermination.lookback_keys(2026, basis: "form_944")).to eq(%w[2024_q1 2024_q2 2024_q3 2024_q4])
  end

  it "accepts documented pre-start zeroes, with a filed return for the first operating quarter" do
    record = create(:federal_deposit_schedule_determination, :reviewed, company: company, basis: "new_employer",
      employer_started_on: Date.new(2025, 6, 1), basis_source: "Synthetic start record",
      lookback_quarters: { "2025_q2" => { "line12" => "15.00", "source" => "Synthetic filed return" } })
    expect(resolve(current: record, line12: 2_500)).to include(line16_box: 2)
  end

  it "accumulates liability across monthly paydays and carries a promotion into the following year" do
    record = create(:federal_deposit_schedule_determination, :reviewed, company: company)
    liabilities = { Date.new(2026, 12, 1) => 50_000, Date.new(2026, 12, 31) => 50_000 }
    expect(resolve(current: record, line12: 2_000, liabilities: liabilities))
      .to include(line16_box: 3, schedule_b_required: true, next_day_trigger_on: "2026-12-31")

    next_year = create(:federal_deposit_schedule_determination, :reviewed, company: company, tax_year: 2027)
    range = Date.new(2027, 10, 1)..Date.new(2027, 12, 31)
    expect(resolve(current: next_year, previous: record, previous_liabilities: liabilities, line12: 3_000, range: range))
      .to include(line16_box: 3, suggested_schedule: "semiweekly", next_day_trigger_on: nil)
  end

  it "does not accumulate monthly or semiweekly liabilities across separate deposit periods" do
    record = create(:federal_deposit_schedule_determination, :reviewed, company: company)
    liabilities = { Date.new(2026, 10, 30) => 50_000, Date.new(2026, 11, 2) => 50_000 }
    expect(resolve(current: record, line12: 100_000, liabilities: liabilities)).to include(line16_box: 2, next_day_trigger_on: nil)
    record.lookback_quarters.values.first["line12"] = "50000.01"
    record.save!
    split_quarter = { Date.new(2026, 9, 30) => 50_000, Date.new(2026, 10, 1) => 50_000 }
    expect(resolve(current: record, line12: 50_000, liabilities: split_quarter)).to include(line16_box: 3, next_day_trigger_on: nil)
    same_period = { Date.new(2026, 10, 1) => 50_000, Date.new(2026, 10, 2) => 50_000 }
    expect(resolve(current: record, line12: 100_000, liabilities: same_period)).to include(next_day_trigger_on: "2026-10-02")
  end

  it "uses the strict small-quarter boundary and rejects the prior-small exception at $100,000" do
    record = create(:federal_deposit_schedule_determination, :reviewed, company: company)
    expect(resolve(current: record, line12: "2499.99")).to include(line16_box: 1, schedule_b_required: false)
    expect(resolve(current: record, line12: 2_500)).to include(line16_box: 2, schedule_b_required: false)
    record.update!(prior_quarter_overrides: { "2026_q3" => { "line12" => "2499.99", "source" => "Synthetic filed return" } })
    expect(resolve(current: record, line12: "99999.99")).to include(line16_box: 1)
    expect(resolve(current: record, line12: 100_000)).to include(line16_box: 2, next_day_trigger_on: nil)
  end

  it "finds a second trigger in a later quarter after switching to semiweekly periods" do
    record = create(:federal_deposit_schedule_determination, :reviewed, company: company,
      next_day_trigger_on: Date.new(2026, 8, 1), next_day_trigger_source: "Synthetic deposit worksheet")
    liabilities = { Date.new(2026, 10, 1) => 50_000, Date.new(2026, 10, 2) => 50_000 }
    expect(resolve(current: record, line12: 2_499, liabilities: liabilities)).to include(line16_box: 3, next_day_trigger_on: "2026-10-02")
  end

  it "leaves unconfirmed small quarters blank even if an unconfirmed trigger was entered" do
    date = Date.new(2026, 10, 1)
    pending = create(:federal_deposit_schedule_determination, company: company,
      next_day_trigger_on: date, next_day_trigger_source: "Synthetic evidence")
    expect(resolve(current: pending, line12: 2_000)).to include(confirmed: false, line16_box: nil, next_day_trigger_on: "2026-10-01")
    expect(resolve(current: pending, line12: 2_000, liabilities: { date => 100_000 })).to include(confirmed: false, line16_box: 3)
  end

  it "uses a sourced prior-year trigger with no prior determination" do
    current = create(:federal_deposit_schedule_determination, :reviewed, company: company,
      prior_year_trigger_on: Date.new(2025, 12, 30), prior_year_no_trigger: false)
    expect(resolve(current: current, line12: 3_000)).to include(confirmed: true, suggested_schedule: "semiweekly", line16_box: 3)
  end

  it "scans a previous-year carry-forward on semiweekly periods" do
    previous = create(:federal_deposit_schedule_determination, :reviewed, company: company,
      prior_year_trigger_on: Date.new(2025, 12, 30), prior_year_no_trigger: false)
    current = create(:federal_deposit_schedule_determination, :reviewed, company: company, tax_year: 2027)
    range = Date.new(2027, 1, 1)..Date.new(2027, 3, 31)
    separated = { Date.new(2026, 10, 1) => 50_000, Date.new(2026, 10, 3) => 50_000 }
    expect(resolve(current: current, previous: previous, previous_liabilities: separated, line12: 3_000, range: range))
      .to include(line16_box: 2)
    same_period = { Date.new(2026, 10, 1) => 50_000, Date.new(2026, 10, 2) => 50_000 }
    expect(resolve(current: current, previous: previous, previous_liabilities: same_period, line12: 3_000, range: range))
      .to include(line16_box: 3)
  end

  it "flags a negative recorded day that could mask a next-day obligation" do
    record = create(:federal_deposit_schedule_determination, :reviewed, company: company)
    liabilities = { Date.new(2026, 10, 1) => 60_000, Date.new(2026, 10, 2) => -20_000, Date.new(2026, 10, 3) => 40_000 }
    expect(resolve(current: record, line12: 80_000, liabilities: liabilities))
      .to include(line16_box: nil, negative_deposit_period_needs_review: true)
  end
end
