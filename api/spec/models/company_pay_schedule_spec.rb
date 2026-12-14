# frozen_string_literal: true

require "rails_helper"

RSpec.describe CompanyPaySchedule do
  let(:company) { create(:company) }
  let(:confirmer) { create(:user, company: company) }

  it "rejects new or changed same-day AIRE paydays and permits closing an existing schedule" do
    create(:time_tracking_source, company: company, source_type: "aire_services")
    schedule = company.company_pay_schedules.build(
      frequency: "weekly", period_rule: "manual", pay_date_rule: "days_after_period_end", pay_date_offset_days: 0,
      timezone: "Pacific/Guam", source: "legacy_system_default", confirmation_status: "needs_confirmation",
      effective_on: Date.new(2026, 1, 1)
    )

    expect(schedule.save).to be(false)
    expect(schedule.errors[:pay_date_offset_days]).to include(described_class::AIRE_PAY_DATE_OFFSET_ERROR)

    schedule.save!(validate: false)
    expect(schedule.update(ends_on: Date.new(2026, 6, 30))).to be(true)
    schedule.update!(pay_date_offset_days: 2)
    expect(schedule.update(pay_date_offset_days: 0)).to be(false)
    expect(schedule.reload.pay_date_offset_days).to eq(2)
  end

  describe "scheduled_pay_date_for" do
    it "returns no scheduled date without a period end" do
      schedule = described_class.new(pay_date_rule: "days_after_period_end", pay_date_offset_days: 5)
      expect(schedule.scheduled_pay_date_for(nil)).to be_nil
    end

    [ 0, 5 ].each do |offset|
      it "keeps the fixed period-end offset of #{offset} days" do
        schedule = described_class.new(pay_date_rule: "days_after_period_end", pay_date_offset_days: offset)
        expect(schedule.scheduled_pay_date_for(Date.new(2026, 10, 31))).to eq(Date.new(2026, 10, 31) + offset)
      end
    end
  end

  it "resolves the configuration effective for a payroll date" do
    old_schedule = described_class.create!(
      company: company,
      frequency: "biweekly",
      period_rule: "manual",
      pay_date_rule: "manual",
      timezone: "Pacific/Guam",
      source: "legacy_system_default",
      confirmation_status: "needs_confirmation",
      effective_on: Date.new(2026, 1, 1),
      ends_on: Date.new(2026, 6, 30)
    )
    current_schedule = described_class.create!(
      company: company,
      frequency: "semimonthly",
      period_rule: "semimonthly",
      pay_date_rule: "manual",
      timezone: "Pacific/Guam",
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      confirmed_by: confirmer,
      confirmed_at: Time.current,
      notes: "Confirmed by the employer",
      effective_on: Date.new(2026, 7, 1)
    )

    expect(described_class.for_date(company.id, Date.new(2026, 6, 15))).to eq(old_schedule)
    expect(described_class.for_date(company.id, Date.new(2026, 7, 15))).to eq(current_schedule)
  end

  it "requires a start weekday for an automatic biweekly rule" do
    schedule = described_class.new(
      company: company,
      frequency: "biweekly",
      period_rule: "biweekly",
      pay_date_rule: "manual",
      effective_on: Date.current
    )

    expect(schedule).not_to be_valid
    expect(schedule.errors[:period_start_weekday]).to include("is required for weekly and biweekly schedules")
    expect(schedule.errors[:period_anchor_date]).to include("is required for a biweekly schedule")
  end

  it "requires a biweekly anchor on the configured start weekday" do
    schedule = described_class.new(
      company: company,
      frequency: "biweekly",
      period_rule: "biweekly",
      period_start_weekday: 0,
      period_anchor_date: Date.new(2026, 8, 10),
      pay_date_rule: "manual",
      effective_on: Date.current
    )

    expect(schedule).not_to be_valid
    expect(schedule.errors[:period_anchor_date]).to include("must fall on the configured period start weekday")
  end

  it "requires confirmation evidence before a rule is marked confirmed" do
    schedule = described_class.new(
      company: company,
      frequency: "semimonthly",
      period_rule: "semimonthly",
      pay_date_rule: "manual",
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      effective_on: Date.current
    )

    expect(schedule).not_to be_valid
    expect(schedule.errors[:confirmed_by]).to include("can't be blank")
    expect(schedule.errors[:notes]).to include("can't be blank")
  end

  describe "semimonthly_nth_weekdays rule and DB CHECK constraints" do
    let(:valid_attrs) do
      {
        company: company,
        frequency: "semimonthly",
        period_rule: "semimonthly_nth_weekdays",
        semimonthly_weekday: 3,
        semimonthly_first_ordinal: 2,
        semimonthly_second_ordinal: 4,
        pay_date_rule: "days_after_period_end",
        pay_date_offset_days: 0,
        timezone: "Pacific/Guam",
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: confirmer,
        confirmed_at: Time.current,
        notes: "Synthetic twice-a-month weekday schedule",
        effective_on: Date.new(2026, 1, 1)
      }
    end

    [ [ 1, 3 ], [ 2, 4 ], [ 2, -1 ], [ 1, 4 ], [ 1, -1 ] ].each do |first_ord, second_ord|
      it "accepts valid ordinal pair [#{first_ord}, #{second_ord}] with offset 0 and offset 5" do
        [ 0, 5 ].each_with_index do |offset, idx|
          schedule = described_class.create!(
            valid_attrs.merge(
              semimonthly_first_ordinal: first_ord,
              semimonthly_second_ordinal: second_ord,
              pay_date_offset_days: offset,
              effective_on: Date.new(2026, 1, 1) + idx,
              ends_on: idx.zero? ? Date.new(2026, 1, 1) : nil
            )
          )
          expect(schedule).to be_nth_weekday_schedule
          expect(schedule.manual_dates?).to be(false)
        end
      end
    end

    [ [ 1, 2 ], [ 2, 3 ], [ 3, 4 ], [ 3, -1 ] ].each do |first_ord, second_ord|
      it "rejects adjacent or disallowed ordinal pair [#{first_ord}, #{second_ord}] in ActiveRecord and PostgreSQL" do
        invalid = described_class.new(valid_attrs.merge(semimonthly_first_ordinal: first_ord, semimonthly_second_ordinal: second_ord))
        expect(invalid).not_to be_valid

        saved = described_class.create!(valid_attrs)
        expect {
          saved.update_columns(semimonthly_first_ordinal: first_ord, semimonthly_second_ordinal: second_ord)
        }.to raise_error(ActiveRecord::StatementInvalid, /company_pay_schedules_semimonthly_ordinals_check/)
      end
    end

    it "rejects non-semimonthly frequency, manual pay_date_rule, and nil offset in ActiveRecord and PostgreSQL" do
      expect(described_class.new(valid_attrs.merge(frequency: "biweekly"))).not_to be_valid
      expect(described_class.new(valid_attrs.merge(pay_date_rule: "manual", pay_date_offset_days: nil))).not_to be_valid
      expect(described_class.new(valid_attrs.merge(pay_date_offset_days: nil))).not_to be_valid

      saved = described_class.create!(valid_attrs)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) { saved.update_columns(frequency: "biweekly") }
      }.to raise_error(ActiveRecord::StatementInvalid, /company_pay_schedules_semimonthly_nth_weekdays_check/)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) { saved.update_columns(pay_date_rule: "manual") }
      }.to raise_error(ActiveRecord::StatementInvalid, /company_pay_schedules_semimonthly_nth_weekdays_check/)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) { saved.update_columns(pay_date_offset_days: nil) }
      }.to raise_error(ActiveRecord::StatementInvalid, /company_pay_schedules_semimonthly_nth_weekdays_check/)
    end

    it "rejects period_start_weekday or period_anchor_date on semimonthly_nth_weekdays in ActiveRecord and PostgreSQL" do
      expect(described_class.new(valid_attrs.merge(period_start_weekday: 3))).not_to be_valid
      expect(described_class.new(valid_attrs.merge(period_anchor_date: Date.new(2026, 1, 7)))).not_to be_valid

      saved = described_class.create!(valid_attrs)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) { saved.update_columns(period_start_weekday: 3) }
      }.to raise_error(ActiveRecord::StatementInvalid, /company_pay_schedules_semimonthly_nth_weekdays_check/)
      expect {
        ActiveRecord::Base.transaction(requires_new: true) { saved.update_columns(period_anchor_date: Date.new(2026, 1, 7)) }
      }.to raise_error(ActiveRecord::StatementInvalid, /company_pay_schedules_semimonthly_nth_weekdays_check/)
    end

    it "rejects non-null semimonthly weekday/ordinal columns on manual, weekly, and classic semimonthly rows" do
      %w[manual weekly semimonthly].each_with_index do |rule, idx|
        base = {
          company: company,
          frequency: rule == "weekly" ? "weekly" : "semimonthly",
          period_rule: rule,
          period_start_weekday: rule == "weekly" ? 0 : nil,
          pay_date_rule: "manual",
          effective_on: Date.new(2025, 1, 1) + (idx * 30),
          ends_on: idx < 2 ? Date.new(2025, 1, 20) + (idx * 30) : nil
        }

        invalid = described_class.new(base.merge(semimonthly_weekday: 3, semimonthly_first_ordinal: 2, semimonthly_second_ordinal: 4))
        expect(invalid).not_to be_valid

        saved = described_class.create!(base)
        expect {
          ActiveRecord::Base.transaction(requires_new: true) { saved.update_columns(semimonthly_weekday: 3) }
        }.to raise_error(ActiveRecord::StatementInvalid, /company_pay_schedules_semimonthly_nth_weekdays_check/)
        expect {
          ActiveRecord::Base.transaction(requires_new: true) { saved.update_columns(semimonthly_first_ordinal: 2, semimonthly_second_ordinal: 4) }
        }.to raise_error(ActiveRecord::StatementInvalid, /company_pay_schedules_semimonthly_nth_weekdays_check/)
      end
    end

    it "rejects out-of-range semimonthly_weekday values in ActiveRecord and PostgreSQL" do
      [ -1, 7 ].each do |bad_weekday|
        expect(described_class.new(valid_attrs.merge(semimonthly_weekday: bad_weekday))).not_to be_valid
      end
      saved = described_class.create!(valid_attrs)
      expect { saved.update_columns(semimonthly_weekday: 7) }
        .to raise_error(ActiveRecord::StatementInvalid, /company_pay_schedules_semimonthly_weekday_check/)
    end
  end
end
