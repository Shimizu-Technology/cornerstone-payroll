# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Fixed semimonthly scheduled paydays" do
  let(:company) { create(:company, pay_frequency: "semimonthly") }
  let!(:schedule) do
    persist_legacy_configuration(CompanyPaySchedule, company: company, frequency: "semimonthly", period_rule: "semimonthly",
      pay_date_rule: "semimonthly_15th_and_month_end", timezone: "Pacific/Guam",
      source: "operator_confirmed", confirmation_status: "needs_confirmation", effective_on: Date.new(2020, 1, 1))
  end

  it "refuses new fixed-payday rows but permits closing the retained schedule" do
    new_schedule = schedule.dup
    expect(new_schedule).not_to be_valid
    expect(new_schedule.errors[:pay_date_rule]).to include(/legacy 15th/)
    expect(schedule.update(ends_on: Date.new(2026, 12, 31))).to be(true)
    expect(schedule.scheduled_pay_date_for(Date.new(2026, 12, 31))).to eq(Date.new(2027, 1, 15))
  end

  it "enforces the offset only on new or changed rules" do
    [ schedule, schedule.dup ].each do |record|
      record.assign_attributes(pay_date_rule: "days_after_period_end", pay_date_offset_days: 8)
      expect(record).not_to be_valid
      expect(record.errors[:pay_date_offset_days]).to include(/at most 7/)
      record.pay_date_offset_days = 7
      expect(record).to be_valid
      expect(record.scheduled_pay_date_for(Date.new(2026, 12, 31))).to eq(Date.new(2027, 1, 7))
    end
  end

  [
    [ "2026-01-15", "2026-01-31" ],
    [ "2026-01-31", "2026-02-15" ],
    [ "2026-02-15", "2026-02-28" ],
    [ "2026-02-28", "2026-03-15" ],
    [ "2028-02-15", "2028-02-29" ],
    [ "2028-02-29", "2028-03-15" ],
    [ "2026-12-31", "2027-01-15" ]
  ].each do |period_end, payday|
    it "keeps #{period_end} scheduled for #{payday} without weekend or holiday adjustment" do
      expect(schedule.scheduled_pay_date_for(Date.iso8601(period_end))).to eq(Date.iso8601(payday))
    end
  end

  it "rejects a shifted regular payday but allows separately identified adjustment runs" do
    period = build(:pay_period, company: company, start_date: Date.new(2026, 8, 1), end_date: Date.new(2026, 8, 15), pay_date: Date.new(2026, 8, 31))
    expect(period).to be_valid
    period.pay_date = Date.new(2026, 9, 1)
    expect(period).not_to be_valid
    expect(period.errors[:pay_date]).to include(/weekends and holidays do not shift/)
    period.run_purpose = "adjustment"
    expect(period).to be_valid
  end

  it "rejects irregular period boundaries under the fixed schedule" do
    period = build(:pay_period, company: company, start_date: Date.new(2026, 8, 2), end_date: Date.new(2026, 8, 15), pay_date: Date.new(2026, 8, 31))
    expect(period).not_to be_valid
    expect(period.errors[:base]).to include(/1st–15th/)
  end

  it "revalidates the scheduled payday when an adjustment becomes a regular run" do
    period = create(:pay_period, company: company, start_date: Date.new(2026, 8, 1), end_date: Date.new(2026, 8, 15),
      pay_date: Date.new(2026, 9, 1), run_purpose: "adjustment")
    expect(period.update(run_purpose: "regular")).to be(false)
    expect(period.errors[:pay_date]).to include(/weekends and holidays do not shift/)
  end

  it "does not retroactively move previously recorded paydays when configuration changes" do
    schedule.update!(pay_date_rule: "manual")
    period = create(:pay_period, company: company, start_date: Date.new(2026, 8, 1), end_date: Date.new(2026, 8, 15), pay_date: Date.new(2026, 9, 1))
    schedule.update_columns(pay_date_rule: "semimonthly_15th_and_month_end")
    expect(period.reload.update(notes: "Historical scheduled date retained")).to be(true)
    expect(period.pay_date).to eq(Date.new(2026, 9, 1))
  end
end
