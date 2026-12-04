# frozen_string_literal: true

require "rails_helper"

RSpec.describe FederalRemittanceDepositDates do
  let(:company) { build_stubbed(:company) }

  def monthly(year: 2026, **attributes)
    build(:federal_deposit_schedule_determination, :reviewed, company:, tax_year: year,
      reviewed_by: build_stubbed(:user, company:), **attributes).tap(&:valid?)
  end

  def deadline_for(payday, determination: monthly, liabilities: { payday => 10_000.to_d }, as_of: Date.new(2027, 12, 31))
    described_class.new(determination:, daily_liabilities: liabilities, as_of:).deadline(payday)
  end

  it "anchors a December payday to the December tax year and uses the next year's calendar" do
    expect(deadline_for(Date.new(2026, 12, 31))).to include(due_on: Date.new(2027, 1, 15), rule: "monthly")
  end

  it "moves a monthly date past a 2026 weekend and federal holiday and a 2027 federal holiday" do
    expect(deadline_for(Date.new(2026, 1, 5))).to include(due_on: Date.new(2026, 2, 17))
    expect(deadline_for(Date.new(2027, 1, 5), determination: monthly(year: 2027))).to include(due_on: Date.new(2027, 2, 16))
  end

  it "pairs the prior business day with the same EFTPS cutoff instant in EST and EDT" do
    expect(deadline_for(Date.new(2026, 1, 5))).to include(
      firm_target_on: Date.new(2026, 2, 13),
      eftps_cutoff_chst: "2026-02-14T11:00:00+10:00")
    expect(deadline_for(Date.new(2026, 11, 5))).to include(
      firm_target_on: Date.new(2026, 12, 14),
      eftps_cutoff_chst: "2026-12-15T11:00:00+10:00")
    expect(deadline_for(Date.new(2026, 6, 8))).to include(
      firm_target_on: Date.new(2026, 7, 14),
      eftps_cutoff_chst: "2026-07-15T10:00:00+10:00")
  end

  it "uses the semiweekly period close and counts three business days in either payday group" do
    semiweekly = monthly(filed_total: "50000.01")
    (2..4).each do |day|
      expect(deadline_for(Date.new(2026, 9, day), determination: semiweekly))
        .to include(due_on: Date.new(2026, 9, 10), rule: "semiweekly")
    end
    (5..8).each do |day|
      expect(deadline_for(Date.new(2026, 9, day), determination: semiweekly))
        .to include(due_on: Date.new(2026, 9, 11), rule: "semiweekly")
    end
  end

  it "counts D.C. Emancipation Day and ignores Guam Liberation Day for IRS deposits" do
    semiweekly = monthly(year: 2027, filed_total: "50000.01")
    expect(deadline_for(Date.new(2027, 4, 13), determination: semiweekly)).to include(due_on: Date.new(2027, 4, 19))
    expect(deadline_for(Date.new(2027, 7, 16), determination: semiweekly)).to include(due_on: Date.new(2027, 7, 21))
  end

  it "accumulates to exactly $100,000, moves the full batch past a holiday and resets to semiweekly" do
    first = Date.new(2026, 7, 1)
    trigger = Date.new(2026, 7, 2)
    after = Date.new(2026, 7, 3)
    liabilities = { first => 40_000, trigger => 60_000, after => 30_000 }
    result = described_class.new(determination: monthly, daily_liabilities: liabilities, as_of: after)

    [ first, trigger ].each do |date|
      expect(result.deadline(date)).to include(due_on: Date.new(2026, 7, 6), rule: "next_business_day")
    end
    expect(result.deadline(after)).to include(due_on: Date.new(2026, 7, 8), rule: "semiweekly")
    expect(result.next_day_trigger?).to be(true)
  end

  it "does not accumulate across monthly or semiweekly deposit periods or across a split return quarter" do
    cases = [
      [ monthly, Date.new(2026, 8, 31), Date.new(2026, 9, 1), Date.new(2026, 9, 15), Date.new(2026, 10, 15), "monthly" ],
      [ monthly(filed_total: "50001"), Date.new(2026, 9, 29), Date.new(2026, 9, 30), Date.new(2026, 10, 2), Date.new(2026, 10, 7), "semiweekly" ],
      [ monthly(filed_total: "50001"), Date.new(2026, 9, 30), Date.new(2026, 10, 1), Date.new(2026, 10, 7), Date.new(2026, 10, 7), "semiweekly" ]
    ]
    cases.each do |det, first, second, first_due, second_due, rule|
      result = described_class.new(determination: det, daily_liabilities: { first => 95_000, second => 10_000 }, as_of: second)
      expect(result.deadline(first)).to include(due_on: first_due, rule:)
      expect(result.deadline(second)).to include(due_on: second_due, rule:)
    end
  end

  it "honors a reviewed external trigger over New Year and confirmed carry-forward on the new determination" do
    new_years_eve = Date.new(2026, 12, 31)
    reviewed = monthly(next_day_trigger_on: new_years_eve, next_day_trigger_source: "Synthetic register")
    new_year = monthly(year: 2027, prior_year_trigger_on: new_years_eve, prior_year_no_trigger: false)

    expect(deadline_for(new_years_eve, determination: reviewed)).to include(due_on: Date.new(2027, 1, 4), rule: "next_business_day")
    expect(deadline_for(Date.new(2027, 1, 6), determination: new_year)).to include(due_on: Date.new(2027, 1, 13), rule: "semiweekly")
  end

  it "permits payment with the return below $2,500 for a closed current quarter" do
    payday = Date.new(2026, 8, 20)
    expect(deadline_for(payday, liabilities: { payday => 2_499.99.to_d })).to eq(status: "may_pay_with_return")
    expect(deadline_for(payday, liabilities: { payday => 2_500 })).to include(rule: "monthly")
    expect(deadline_for(payday, liabilities: { payday => 2_400 }, as_of: payday)).to include(rule: "monthly")
  end

  it "uses a filed small prior quarter and disqualifies the entire quarter when a next-day trigger occurs" do
    payday = Date.new(2026, 7, 1)
    trigger = Date.new(2026, 8, 12)
    with_prior = monthly(prior_quarter_overrides: { "2026_q2" => { "line12" => "2499.99", "source" => "Synthetic filed 941" } })

    expect(deadline_for(payday, determination: with_prior)).to eq(status: "may_pay_with_return")
    expect(deadline_for(payday, determination: with_prior, liabilities: { payday => 3_000, trigger => 100_000 }))
      .to include(due_on: Date.new(2026, 8, 17), rule: "monthly")
  end

  it "needs a confirmed determination even when a single day reaches $100,000" do
    payday = Date.new(2027, 1, 5)
    expect(deadline_for(payday, determination: nil, liabilities: { payday => 100_000 })).to eq(status: "needs_determination")
  end

  it "holds a signed correction for review instead of using it to offset a possible trigger" do
    payday = Date.new(2026, 7, 3)
    expect(deadline_for(payday, liabilities: { payday - 1 => -2_000, payday => 100_000 }))
      .to eq(status: "needs_liability_review")
  end
end

RSpec.describe GuamRemittanceDepositDates do
  def deadline_for(payday, quarters:, as_of: Date.new(2027, 12, 31), recorded: ->(_quarter) { true })
    described_class.new(as_of:, history_starts_on: Date.new(2024, 7, 1), quarter_recorded: recorded,
      quarter_total: ->(quarter) { quarters.fetch(quarter, 0.to_d) }).deadline(payday)
  end

  it "holds the proposal when a lookback quarter has no records instead of counting it as zero" do
    payday = Date.new(2027, 1, 6)
    quarters = { Date.new(2027, 1, 1) => 10_000.to_d, Date.new(2025, 7, 1) => 30_000.to_d,
                 Date.new(2025, 10, 1) => 30_000.to_d, Date.new(2026, 4, 1) => 30_000.to_d }
    missing = Date.new(2026, 1, 1)
    result = deadline_for(payday, quarters:, recorded: ->(quarter) { quarter != missing })
    expect(result).to include(status: "needs_lookback_review", reason: /Jan 1, 2026/)
    expect(result).not_to have_key(:due_on)
  end

  it "requires a deposit at exactly $2,500 and shows the return option below it for a closed quarter" do
    payday = Date.new(2026, 8, 20)
    expect(deadline_for(payday, quarters: { Date.new(2026, 7, 1) => 2_500 })).to include(due_on: Date.new(2026, 9, 15))
    expect(deadline_for(payday, quarters: { Date.new(2026, 7, 1) => 2_499.99.to_d })).to eq(status: "may_pay_with_return")
    expect(deadline_for(payday, quarters: { Date.new(2026, 7, 1) => 2_499.99.to_d }, as_of: payday))
      .to eq(status: "needs_quarter_total")
  end

  it "uses the four July–June W-1 quarters and keeps the $50,000 boundary monthly" do
    payday = Date.new(2027, 7, 16)
    quarters = { Date.new(2025, 4, 1) => 90_000, Date.new(2025, 7, 1) => 12_500,
      Date.new(2025, 10, 1) => 12_500, Date.new(2026, 1, 1) => 12_500, Date.new(2026, 4, 1) => 12_500,
      Date.new(2026, 7, 1) => 90_000, Date.new(2027, 7, 1) => 2_500 }

    expect(deadline_for(payday, quarters:)).to include(due_on: Date.new(2027, 8, 16), rule: "monthly")
    quarters[Date.new(2026, 4, 1)] += 1
    expect(deadline_for(payday, quarters:)).to include(due_on: Date.new(2027, 7, 22), rule: "semiweekly")
  end

  it "uses the usual semiweekly weekday through an intervening holiday and assumes no next-day rule" do
    payday = Date.new(2026, 9, 4)
    quarters = { Date.new(2025, 4, 1) => 51_000, Date.new(2026, 7, 1) => 100_000 }
    expect(deadline_for(payday, quarters:)).to include(due_on: Date.new(2026, 9, 9), rule: "semiweekly")
    expect(deadline_for(Date.new(2026, 9, 8), quarters:)).to include(due_on: Date.new(2026, 9, 11), rule: "semiweekly")
  end
end
