# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaySchedule::NextPayday do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "admin") }
  # Saturday, Dec 12, 2026 in Guam.
  let(:today) { Date.new(2026, 12, 12) }

  def schedule!(confirmed: true, **attributes)
    company.company_pay_schedules.create!(
      { frequency: "semimonthly", period_rule: "semimonthly", pay_date_rule: "days_after_period_end", pay_date_offset_days: 3,
        timezone: "Pacific/Guam", effective_on: Date.new(2026, 1, 1) }.merge(attributes).merge(
          confirmed ? { source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: actor, confirmed_at: Time.current,
                        notes: "Synthetic confirmed calendar" } : {}
        )
    )
  end

  def biweekly!(offset:, **attributes)
    # Periods run Monday to the second Sunday: Nov 30 - Dec 13, Dec 14 - 27, ...
    schedule!(frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 1, period_anchor_date: Date.new(2026, 11, 30),
      pay_date_offset_days: offset, **attributes)
  end

  def run!(start_date, end_date, pay_date, status: "committed", schedule: nil, **attributes)
    create(:pay_period, company: company, start_date: start_date, end_date: end_date, pay_date: pay_date, status: status,
      committed_at: (Time.current if status == "committed"), company_pay_schedule: schedule, **attributes)
  end

  def result
    described_class.for(company, today: today)
  end

  it "expects the biweekly schedule's next payday when no pay period exists" do
    biweekly!(offset: 5)

    expect(result).to have_attributes(pay_date: Date.new(2026, 12, 18), expected: true, pay_period: nil)
  end

  it "adds the schedule's pay-date offset to the period end" do
    biweekly!(offset: 2)

    expect(result.pay_date).to eq(Date.new(2026, 12, 15))
  end

  it "expects the semimonthly schedule's next payday" do
    schedule!(pay_date_offset_days: 3)

    # Dec 1 - 15, paid three days later.
    expect(result).to have_attributes(pay_date: Date.new(2026, 12, 18), expected: true)
  end

  it "expects the weekly schedule's next payday" do
    schedule!(frequency: "weekly", period_rule: "weekly", period_start_weekday: 1, period_anchor_date: Date.new(2026, 12, 7),
      pay_date_offset_days: 4)

    # Dec 7 - 13, paid Thursday Dec 17.
    expect(result).to have_attributes(pay_date: Date.new(2026, 12, 17), expected: true)
  end

  it "shows nothing for a monthly schedule, whose period dates are set by hand" do
    schedule!(frequency: "monthly", period_rule: "manual", pay_date_rule: "manual", pay_date_offset_days: nil)

    expect(result).to be_nil
  end

  it "shows a monthly company's real pay period" do
    monthly = schedule!(frequency: "monthly", period_rule: "manual", pay_date_rule: "manual", pay_date_offset_days: nil)
    run!(Date.new(2026, 12, 1), Date.new(2026, 12, 31), Date.new(2027, 1, 5), schedule: monthly)

    expect(result).to have_attributes(pay_date: Date.new(2027, 1, 5), expected: false)
  end

  it "shows nothing with no schedule, an unconfirmed schedule, or one with manual pay dates" do
    expect(result).to be_nil

    biweekly!(offset: 5, confirmed: false)
    expect(result).to be_nil

    CompanyPaySchedule.where(company_id: company.id).delete_all
    schedule!(pay_date_rule: "manual", pay_date_offset_days: nil)
    expect(result).to be_nil
  end

  it "lets a real pay period win over the schedule" do
    schedule = biweekly!(offset: 5)
    # Staff moved this cycle's payday to Thursday.
    period = run!(Date.new(2026, 11, 30), Date.new(2026, 12, 13), Date.new(2026, 12, 17), status: "draft", schedule: schedule)

    expect(result).to have_attributes(pay_date: Date.new(2026, 12, 17), expected: false, pay_period: period)
  end

  it "shows nothing rather than a projection when the next real run's date isn't settled" do
    unconfirmed = biweekly!(offset: 5, confirmed: false)
    run!(Date.new(2026, 11, 30), Date.new(2026, 12, 13), Date.new(2026, 12, 18), status: "draft", schedule: unconfirmed)

    expect(result).to be_nil
  end

  it "projects the cycle after the last regular run, not one already run" do
    biweekly!(offset: 5)
    # Nov 30 - Dec 13 was paid early, on Dec 14: the next expected payday is the following cycle's.
    run!(Date.new(2026, 11, 30), Date.new(2026, 12, 13), Date.new(2026, 12, 14))

    expect(described_class.for(company, today: Date.new(2026, 12, 16))).to have_attributes(pay_date: Date.new(2027, 1, 1), expected: true)
  end

  it "doesn't let a voided run with no replacement move the projection past its cycle" do
    schedule = biweekly!(offset: 5)
    run!(Date.new(2026, 11, 30), Date.new(2026, 12, 13), Date.new(2026, 12, 18), schedule: schedule,
      correction_status: "voided", voided_at: Time.current)

    # Nov 30 - Dec 13 still has to be paid: it's the next expected payday, not the cycle after.
    expect(result).to have_attributes(pay_date: Date.new(2026, 12, 18), expected: true)
  end

  it "projects nothing while today's schedule is unconfirmed, even with a confirmed one starting later" do
    # Today's schedule is unconfirmed and ends Dec 13; a confirmed weekly one starts Dec 14.
    schedule!(confirmed: false, frequency: "weekly", period_rule: "weekly", period_start_weekday: 1,
      period_anchor_date: Date.new(2026, 12, 7), pay_date_offset_days: 5, ends_on: Date.new(2026, 12, 13))
    schedule!(frequency: "weekly", period_rule: "weekly", period_start_weekday: 1, period_anchor_date: Date.new(2026, 12, 14),
      pay_date_offset_days: 5, effective_on: Date.new(2026, 12, 14))
    # A voided Dec 7 - 13 run, payable Dec 18.
    run!(Date.new(2026, 12, 7), Date.new(2026, 12, 13), Date.new(2026, 12, 18), correction_status: "voided", voided_at: Time.current)

    expect(result).to be_nil
  end

  it "skips a cycle whose payday already passed" do
    biweekly!(offset: 5)

    expect(described_class.for(company, today: Date.new(2026, 12, 19))).to have_attributes(pay_date: Date.new(2027, 1, 1))
    expect(described_class.for(company, today: Date.new(2026, 12, 18))).to have_attributes(pay_date: Date.new(2026, 12, 18))
  end

  it "skips a payday that was already paid today and expects the next one" do
    schedule = biweekly!(offset: 5)
    paid_today = Date.new(2026, 12, 18)
    run!(Date.new(2026, 11, 30), Date.new(2026, 12, 13), paid_today, schedule: schedule)

    expect(described_class.for(company, today: paid_today)).to have_attributes(pay_date: Date.new(2027, 1, 1), expected: true)
    # The day before, that run is still the next payday.
    expect(described_class.for(company, today: paid_today - 1)).to have_attributes(pay_date: paid_today, expected: false)
  end

  it "still shows today's payday while that run isn't committed yet" do
    schedule = biweekly!(offset: 5)
    run!(Date.new(2026, 11, 30), Date.new(2026, 12, 13), Date.new(2026, 12, 18), status: "approved", schedule: schedule)

    expect(described_class.for(company, today: Date.new(2026, 12, 18))).to have_attributes(pay_date: Date.new(2026, 12, 18), expected: false)
  end

  it "decides 'paid today' in Guam time" do
    schedule = biweekly!(offset: 5)
    run!(Date.new(2026, 11, 30), Date.new(2026, 12, 13), Date.new(2026, 12, 18), schedule: schedule)

    # 1 p.m. UTC on Dec 17 is 11 p.m. on Dec 17 in Guam: payday is tomorrow.
    travel_to(Time.utc(2026, 12, 17, 13)) { expect(described_class.for(company)).to have_attributes(pay_date: Date.new(2026, 12, 18), expected: false) }
    # 3 p.m. UTC on Dec 17 is already Dec 18 in Guam: paid today, so the next one is expected.
    travel_to(Time.utc(2026, 12, 17, 15)) { expect(described_class.for(company)).to have_attributes(pay_date: Date.new(2027, 1, 1), expected: true) }
  end

  it "ignores other companies' runs" do
    biweekly!(offset: 5)
    create(:pay_period, company: create(:company), start_date: Date.new(2026, 11, 30), end_date: Date.new(2026, 12, 13),
      pay_date: Date.new(2026, 12, 14), status: "committed", committed_at: Time.current)

    expect(result).to have_attributes(pay_date: Date.new(2026, 12, 18), expected: true)
  end

  it "counts Guam days, not the server's" do
    biweekly!(offset: 5)

    # 10 a.m. UTC on Dec 18 is already 8 p.m. in Guam: still payday.
    travel_to(Time.utc(2026, 12, 18, 10)) { expect(described_class.for(company)&.pay_date).to eq(Date.new(2026, 12, 18)) }
    # 3 p.m. UTC on Dec 18 is Dec 19 in Guam: that payday has passed.
    travel_to(Time.utc(2026, 12, 18, 15)) { expect(described_class.for(company)&.pay_date).to eq(Date.new(2027, 1, 1)) }
  end
end
