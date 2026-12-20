# frozen_string_literal: true

require "rails_helper"

RSpec.describe CompanyPayScheduleChangeService do
  let(:company) { create(:company, pay_frequency: "biweekly") }
  let(:actor) { create(:user, company: company, role: "admin") }
  let(:schedule_attributes) do
    {
      frequency: "biweekly",
      period_rule: "biweekly",
      period_start_weekday: 0,
      period_anchor_date: Date.new(2026, 8, 9),
      pay_date_rule: "days_after_period_end",
      pay_date_offset_days: 6,
      timezone: "Pacific/Guam",
      notes: "Confirmed by employer"
    }
  end
  let(:workweek_attributes) do
    {
      starts_on_weekday: 0,
      starts_at_minutes: 0,
      timezone: "Pacific/Guam",
      notes: "Confirmed by employer"
    }
  end

  before do
    company.company_pay_schedules.create!(
      frequency: "biweekly",
      period_rule: "manual",
      pay_date_rule: "manual",
      timezone: "Pacific/Guam",
      source: "legacy_system_default",
      confirmation_status: "needs_confirmation",
      effective_on: Date.new(2026, 1, 1)
    )
    company.company_workweeks.create!(
      starts_on_weekday: 0,
      starts_at_minutes: 0,
      timezone: "Pacific/Guam",
      source: "legacy_system_default",
      confirmation_status: "needs_confirmation",
      effective_on: Date.new(2026, 1, 1)
    )
    allow_any_instance_of(described_class).to receive(:configuration_date).and_return(Date.new(2026, 8, 3))
  end

  it "does not silently replace a queued future configuration" do
    described_class.call!(
      company: company,
      actor: actor,
      effective_on: Date.new(2026, 8, 10),
      schedule_attributes: schedule_attributes,
      workweek_attributes: workweek_attributes
    )
    queued_schedule = company.company_pay_schedules.find_by!(ends_on: nil)
    queued_workweek = company.company_workweeks.find_by!(ends_on: nil)

    expect do
      described_class.call!(
        company: company,
        actor: actor,
        effective_on: Date.new(2026, 8, 24),
        schedule_attributes: schedule_attributes.merge(period_anchor_date: Date.new(2026, 8, 23)),
        workweek_attributes: workweek_attributes
      )
    end.to raise_error(described_class::ChangeError, /future configuration is already scheduled for 2026-08-10/)

    expect(queued_schedule.reload).to have_attributes(ends_on: nil, effective_on: Date.new(2026, 8, 10))
    expect(queued_workweek.reload).to have_attributes(ends_on: nil, effective_on: Date.new(2026, 8, 10))
    expect(company.company_pay_schedules.count).to eq(2)
    expect(company.company_workweeks.count).to eq(2)
  end

  describe "unified holiday-rule versioning via ClientOperatingProfiles::UpdateService" do
    let(:nth_schedule_attributes) do
      {
        frequency: "semimonthly",
        period_rule: "semimonthly_nth_weekdays",
        semimonthly_weekday: 3,
        semimonthly_first_ordinal: 2,
        semimonthly_second_ordinal: 4,
        pay_date_rule: "days_after_period_end",
        pay_date_offset_days: 0,
        timezone: "Pacific/Guam",
        notes: "Confirmed synthetic 2nd & 4th Wednesday schedule"
      }
    end

    it "persists schedule and next_business_day operating profile atomically without a draft period and overrides legacy no_shift baseline" do
      company.update!(pay_frequency: "semimonthly", payday_rule_baseline: "no_shift")
      effective_on = Date.new(2026, 8, 13)
      expect(company.pay_periods).to be_empty
      expect(PaydayRule.settings_for(company, on: effective_on).first).to eq("no_shift")

      schedule, workweek = described_class.call!(
        company: company,
        actor: actor,
        effective_on: effective_on,
        schedule_attributes: nth_schedule_attributes,
        workweek_attributes: workweek_attributes,
        payday_non_business_day_rule: "next_business_day",
        operating_profile_lock_version: 0
      )

      expect(schedule).to have_attributes(
        period_rule: "semimonthly_nth_weekdays",
        semimonthly_weekday: 3,
        semimonthly_first_ordinal: 2,
        semimonthly_second_ordinal: 4,
        pay_date_offset_days: 0,
        effective_on: effective_on
      )
      expect(workweek.effective_on).to eq(effective_on)
      expect(PaydayRule.settings_for(company, on: effective_on - 1).first).to eq("no_shift")
      expect(PaydayRule.settings_for(company, on: effective_on).first).to eq("next_business_day")
      expect(company.client_operating_profiles.history_order.first).to have_attributes(
        effective_on: effective_on,
        lock_version: 1
      )
    end

    it "refuses a semimonthly_nth_weekdays effective_on that is not an on-grid period start and suggests the nearest valid dates" do
      company.update!(pay_frequency: "semimonthly")

      expect {
        described_class.call!(
          company: company,
          actor: actor,
          effective_on: Date.new(2026, 12, 15),
          schedule_attributes: nth_schedule_attributes,
          workweek_attributes: workweek_attributes
        )
      }.to raise_error(
        described_class::ChangeError,
        "Start this schedule on the first day of a pay period (for example Thu Dec 10, 2026 or Thu Dec 24, 2026)."
      )

      expect(company.company_pay_schedules.count).to eq(1)
      expect(company.company_pay_schedules.find_by!(ends_on: nil).ends_on).to be_nil

      # When the previous configuration starts on Dec 10, only the later valid start (Thu Dec 24, 2026) is suggested
      company.company_pay_schedules.find_by!(ends_on: nil).update_columns(effective_on: Date.new(2026, 12, 10))
      company.company_workweeks.find_by!(ends_on: nil).update_columns(effective_on: Date.new(2026, 12, 10))
      allow_any_instance_of(described_class).to receive(:configuration_date).and_return(Date.new(2026, 12, 10))

      expect {
        described_class.call!(
          company: company,
          actor: actor,
          effective_on: Date.new(2026, 12, 15),
          schedule_attributes: nth_schedule_attributes,
          workweek_attributes: workweek_attributes
        )
      }.to raise_error(
        described_class::ChangeError,
        "Start this schedule on the first day of a pay period (for example Thu Dec 24, 2026)."
      )
    end

    it "does not create a new ClientOperatingProfile version when payday_non_business_day_rule matches the already-effective rule" do
      company.update!(pay_frequency: "semimonthly", payday_rule_baseline: nil)
      effective_on = Date.new(2026, 8, 13)
      current_rule = PaydayRule.settings_for(company, on: effective_on).first

      expect {
        described_class.call!(
          company: company,
          actor: actor,
          effective_on: effective_on,
          schedule_attributes: nth_schedule_attributes,
          workweek_attributes: workweek_attributes,
          payday_non_business_day_rule: current_rule,
          operating_profile_lock_version: 0
        )
      }.not_to change(ClientOperatingProfile, :count)
    end

    it "rolls back schedule and workweek atomically when operating_profile_lock_version is stale" do
      company.update!(pay_frequency: "semimonthly", payday_rule_baseline: "no_shift")
      effective_on = Date.new(2026, 8, 13)
      ClientOperatingProfiles::UpdateService.new(
        company: company,
        actor: actor,
        effective_on: Date.new(2026, 7, 1).iso8601,
        changes: { PaydayRule::RULE_SETTING => "keep_in_calendar_year" },
        reason: "Initial holiday rule",
        lock_version: 0
      ).call

      expect {
        described_class.call!(
          company: company,
          actor: actor,
          effective_on: effective_on,
          schedule_attributes: nth_schedule_attributes,
          workweek_attributes: workweek_attributes,
          payday_non_business_day_rule: "next_business_day",
          operating_profile_lock_version: 0
        )
      }.to raise_error(ClientOperatingProfiles::UpdateService::Conflict)

      expect(company.company_pay_schedules.count).to eq(1)
      expect(company.company_pay_schedules.find_by!(ends_on: nil).period_rule).to eq("manual")
      expect(company.company_workweeks.count).to eq(1)
      expect(PaydayRule.settings_for(company, on: effective_on).first).to eq("keep_in_calendar_year")
    end

    %w[calculated approved committed retired_history].each do |period_status|
      it "rejects a holiday-rule change overlapping a #{period_status} period and rolls back atomically" do
        company.update!(pay_frequency: "semimonthly", payday_rule_baseline: "no_shift")
        period = create(:pay_period, company: company, status: "calculated",
          start_date: Date.new(2026, 8, 1), end_date: Date.new(2026, 8, 15), pay_date: Date.new(2026, 8, 15))
        case period_status
        when "approved"
          period.update_columns(status: "approved")
        when "committed"
          period.update_columns(status: "committed", committed_at: Time.current)
        when "retired_history"
          batch = create(:historical_import_batch, company: company, status: "locked", locked_at: Time.current)
          period.update_columns(status: "retired_history", retired_to_historical_import_batch_id: batch.id)
        end

        expect {
          described_class.call!(
            company: company,
            actor: actor,
            effective_on: Date.new(2026, 8, 13),
            schedule_attributes: nth_schedule_attributes,
            workweek_attributes: workweek_attributes,
            payday_non_business_day_rule: "next_business_day",
            operating_profile_lock_version: 0
          )
        }.to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /calculated, approved, or committed/)

        expect(company.company_pay_schedules.count).to eq(1)
        expect(company.company_pay_schedules.find_by!(ends_on: nil)).to have_attributes(period_rule: "manual", ends_on: nil)
        expect(company.company_workweeks.count).to eq(1)
        expect(company.client_operating_profiles.count).to eq(0)
      end
    end

    it "still requires a draft pay period when ClientOperatingProfiles::UpdateService changes a non-payday-rule setting" do
      expect {
        ClientOperatingProfiles::UpdateService.new(
          company: company,
          actor: actor,
          effective_on: Date.new(2026, 8, 10).iso8601,
          changes: { "tips.default" => "already_paid_out" },
          reason: "Should require a draft period",
          lock_version: 0
        ).call
      }.to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /start of a draft pay period/)
    end

    it "still blocks a payday-rule-only edit from splitting an active draft pay period" do
      create(:pay_period, company: company, status: "draft",
        start_date: Date.new(2026, 8, 1), end_date: Date.new(2026, 8, 15), pay_date: Date.new(2026, 8, 15))

      expect {
        ClientOperatingProfiles::UpdateService.new(
          company: company,
          actor: actor,
          effective_on: Date.new(2026, 8, 10).iso8601,
          changes: { PaydayRule::RULE_SETTING => "next_business_day" },
          reason: "Cannot split draft period",
          lock_version: 0
        ).call
      }.to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /start of a draft pay period/)
    end
  end

  describe "the time-tracking lock rule while the company uses the time cutoff (W-D)" do
    def change!(as:, verified: false, **attributes)
      described_class.call!(company: company, actor: as, effective_on: Date.new(2026, 8, 9), cutoff_rule_verified: verified,
        schedule_attributes: schedule_attributes.merge(attributes), workweek_attributes: workweek_attributes)
    end

    let(:org_admin) { create(:user, company: company, organization: company.organization, role: "org_admin") }

    it "lets only organization admins change the rule, its days or its time, and leaves the rest to the usual access" do
      set_time_cutoff_mode!(company, "remind")
      current = company.company_pay_schedules.find_by!(ends_on: nil)
      keep = described_class::TIME_CUTOFF_RULE_FIELDS.index_with { |field| current[field] }

      { time_tracking_cutoff_rule: "after_previous_regular_payday", time_tracking_cutoff_days: current.time_tracking_cutoff_days - 1,
        payroll_cutoff_at_minutes: current.payroll_cutoff_at_minutes - 60 }.each do |field, value|
        expect { change!(as: actor, **keep, field => value) }.to raise_error(described_class::CutoffRuleForbidden, /organization admin/), field.to_s
      end
      expect(company.company_pay_schedules.count).to eq(1)

      expect(change!(as: actor, **keep).first).to be_persisted
    end

    it "leaves it to anyone with schedule access while the cutoff is off" do
      days = company.company_pay_schedules.find_by!(ends_on: nil).time_tracking_cutoff_days - 1
      expect(change!(as: actor, time_tracking_cutoff_days: days).first.time_tracking_cutoff_days).to eq(days)
    end

    it "lets an organization admin change it while the cutoff is on, only after a fresh sign-in check" do
      set_time_cutoff_mode!(company, "lock")
      days = company.company_pay_schedules.find_by!(ends_on: nil).time_tracking_cutoff_days - 1
      expect { change!(as: org_admin, time_tracking_cutoff_days: days) }.to raise_error(described_class::CutoffRuleUnverified)
      expect(change!(as: org_admin, verified: true, time_tracking_cutoff_days: days).first.time_tracking_cutoff_days).to eq(days)
    end
  end
end
