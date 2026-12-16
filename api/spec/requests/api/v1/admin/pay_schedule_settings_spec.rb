# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::PayScheduleSettings", type: :request do
  let(:company) { create(:company, pay_frequency: "biweekly") }
  let(:admin_user) { create(:user, company: company, role: "admin") }

  before do
    allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController).to receive(:current_company).and_return(company)
    allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController).to receive(:current_user).and_return(admin_user)
  end

  it "returns transparent unconfirmed defaults before configuration" do
    get "/api/v1/admin/pay_schedule_settings"

    expect(response).to have_http_status(:ok)
    settings = response.parsed_body.fetch("pay_schedule_settings")
    expect(settings.dig("pay_schedule", "period_rule")).to eq("manual")
    expect(settings.dig("pay_schedule", "payroll_cutoff_days_before")).to eq(7)
    expect(settings.dig("pay_schedule", "time_tracking_cutoff_rule")).to eq("before_pay_date")
    expect(settings.dig("pay_schedule", "time_tracking_cutoff_days")).to eq(7)
    expect(settings.dig("pay_schedule", "payroll_cutoff_at_minutes")).to eq(1_020)
    expect(settings.dig("workweek", "source")).to eq("legacy_system_default")
    expect(settings.dig("workweek", "confirmation_status")).to eq("needs_confirmation")
  end

  it "lets accountants read but not change client schedule configuration" do
    accountant = create(:user, company: company, organization: company.organization, role: "accountant")
    allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController)
      .to receive(:current_user).and_return(accountant)

    get "/api/v1/admin/pay_schedule_settings"
    expect(response).to have_http_status(:ok)

    put "/api/v1/admin/pay_schedule_settings", params: { pay_schedule_settings: {} }
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("error")).to eq("Manager, admin, or Client management access required")
  end

  it "creates a confirmed effective-dated schedule and legal workweek" do
    put "/api/v1/admin/pay_schedule_settings", params: {
      pay_schedule_settings: {
        effective_on: "2026-08-10",
        pay_schedule: {
          frequency: "biweekly",
          period_rule: "biweekly",
          period_start_weekday: 0,
          period_anchor_date: "2026-08-09",
          pay_date_rule: "days_after_period_end",
          pay_date_offset_days: 6,
          payroll_cutoff_days_before: 7,
          time_tracking_cutoff_rule: "after_previous_regular_payday",
          time_tracking_cutoff_days: 7,
          payroll_cutoff_at_minutes: 990,
          timezone: "Pacific/Guam",
          notes: "Confirmed by client"
        },
        workweek: {
          starts_on_weekday: 0,
          starts_at_minutes: 0,
          timezone: "Pacific/Guam",
          notes: "Confirmed by client"
        }
      }
    }

    expect(response).to have_http_status(:ok)
    expect(company.company_pay_schedules.last).to have_attributes(
      confirmation_status: "confirmed",
      payroll_cutoff_days_before: 7,
      time_tracking_cutoff_rule: "after_previous_regular_payday",
      time_tracking_cutoff_days: 7,
      payroll_cutoff_at_minutes: 990
    )
    expect(response.parsed_body.dig("pay_schedule_settings", "pay_schedule")).to include(
      "payroll_cutoff_days_before" => 7,
      "time_tracking_cutoff_rule" => "after_previous_regular_payday",
      "time_tracking_cutoff_days" => 7,
      "payroll_cutoff_at_minutes" => 990
    )
    expect(company.company_workweeks.last).to be_confirmed
    expect(company.company_workweeks.last.confirmed_by).to eq(admin_user)
  end

  it "shows the next firm dates after saving a weekly rule without an anchor" do
    allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 8, 10))
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin_user)
    put "/api/v1/admin/pay_schedule_settings", params: {
      pay_schedule_settings: {
        effective_on: "2026-08-09",
        pay_schedule: {
          frequency: "weekly", period_rule: "weekly", period_start_weekday: 0, period_anchor_date: nil,
          pay_date_rule: "days_after_period_end", pay_date_offset_days: 6, timezone: "Pacific/Guam", notes: "Confirmed by client"
        },
        workweek: {
          starts_on_weekday: 1, starts_at_minutes: 0, timezone: "Pacific/Guam", notes: "Confirmed by client"
        }
      }
    }

    expect(response).to have_http_status(:ok), response.body
    settings = response.parsed_body.fetch("pay_schedule_settings")
    expect(settings.fetch("pay_schedule")).to include("confirmation_status" => "confirmed", "period_anchor_date" => nil)
    expect(settings.fetch("next_firm_schedule")).to include(
      "start_date" => "2026-08-09", "end_date" => "2026-08-15", "pay_date" => "2026-08-21"
    )
  end

  describe "confirming just the workweek for a past draft" do
    let(:period_start) { Date.new(2026, 8, 2) }
    let!(:legacy_workweek) do
      company.company_workweeks.create!(starts_on_weekday: 0, effective_on: period_start - 28)
    end
    let!(:draft) do
      create(:pay_period, company: company, start_date: period_start, end_date: period_start + 13, pay_date: period_start + 19)
    end
    let!(:later_schedule) do
      company.company_pay_schedules.create!(frequency: "biweekly", period_rule: "manual", pay_date_rule: "manual",
        timezone: "Pacific/Guam", effective_on: period_start + 14)
    end

    def confirm_workweek(date = period_start, weekday: 0)
      put "/api/v1/admin/pay_schedule_settings", params: {
        pay_schedule_settings: {
          effective_on: date.iso8601, workweek_only: true,
          workweek: { starts_on_weekday: weekday, starts_at_minutes: 0, timezone: "Pacific/Guam", notes: "Confirmed by employer" }
        }
      }
    end

    it "records a bounded workweek confirmation, preserves the draft and posted pay, and leaves cadence intact" do
      legacy_workweek.update!(ends_on: period_start + 13)
      later_workweek = company.company_workweeks.create!(starts_on_weekday: 1, effective_on: period_start + 14)
      committed = create(:pay_period, :committed, company: company, start_date: period_start - 14,
        end_date: period_start - 1, pay_date: period_start + 5)
      draft_item = create(:payroll_item, pay_period: draft, company: company, hours_worked: 17, gross_pay: 340)
      committed_item = create(:payroll_item, pay_period: committed, company: company, hours_worked: 28, gross_pay: 560)
      original_payroll = [ draft, draft_item, committed, committed_item ].map(&:attributes)

      expect { confirm_workweek }.not_to change { later_schedule.reload.attributes }

      expect(response).to have_http_status(:ok)
      confirmed = CompanyWorkweek.for_date(company.id, period_start)
      expect(confirmed).to have_attributes(confirmation_status: "confirmed", ends_on: draft.end_date)
      expect(CompanyWorkweek.for_date(company.id, draft.end_date + 1)).to eq(later_workweek)
      expect([ draft, draft_item, committed, committed_item ].map { |record| record.reload.attributes }).to eq(original_payroll)
      expect(AuditLog.find_by!(action: "confirm_company_workweek", record_id: confirmed.id)).to have_attributes(
        user: admin_user, metadata: hash_including("prior_company_workweek_id" => legacy_workweek.id, "effective_on" => period_start.iso8601)
      )
      expect(PayPeriodConfirmedWorkweekAdoptionService.candidate_for(draft)).to eq(confirmed)
    end

    it "refuses to split a draft across two effective workweeks" do
      expect { confirm_workweek(period_start + 1) }.not_to change(CompanyWorkweek, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(legacy_workweek.reload.ends_on).to be_nil
    end

    it "preserves the pinned workweek when a backdate would change the draft's legal boundary" do
      expect { confirm_workweek(weekday: 1) }.not_to change(CompanyWorkweek, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("This draft uses a different weekday")
      expect(draft.reload.company_workweek).to eq(legacy_workweek)
      expect(legacy_workweek.reload.ends_on).to be_nil
    end

    it "refuses to backdate over committed payroll" do
      draft.update_columns(status: "committed", committed_at: Time.current)

      expect { confirm_workweek }.not_to change(CompanyWorkweek, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("overlaps finalized or published payroll")
    end
  end

  describe "confirming a workweek without an overlapping pay period" do
    let(:today) { Date.new(2026, 8, 30) }
    let!(:legacy_workweek) do
      company.company_workweeks.create!(starts_on_weekday: 0, effective_on: today - 60)
    end

    before { allow(PayrollBusinessClock).to receive(:today).and_return(today) }

    def confirm_workweek(effective_on, workweek: {}, **settings)
      put "/api/v1/admin/pay_schedule_settings", params: {
        pay_schedule_settings: {
          effective_on: effective_on.iso8601, workweek_only: true,
          workweek: { starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
                      notes: "Confirmed by employer" }.merge(workweek),
          **settings
        }
      }
    end

    it "refuses a future confirmation even when the boundary matches" do
      expect { confirm_workweek(today + 30) }.not_to change(CompanyWorkweek, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("Choose today or an earlier date to confirm the workweek only.")
      expect(legacy_workweek.reload.ends_on).to be_nil
    end

    { starts_on_weekday: 3, starts_at_minutes: 60, timezone: "Pacific/Saipan" }.each do |field, value|
      it "requires a full schedule change to backdate a different #{field}" do
        confirm_workweek(today - 7, workweek: { field => value })

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("error")).to eq("Use the full schedule change to update the workweek weekday, start time, or timezone.")
        expect(company.company_workweeks.count).to eq(1)
        expect(legacy_workweek.reload.ends_on).to be_nil
      end
    end

    it "allows a same-boundary confirmation effective today" do
      expect { confirm_workweek(today) }.to change(CompanyWorkweek, :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(legacy_workweek.reload.ends_on).to eq(today - 1)
    end

    it "reports conflicting schedule parameters separately from invalid dates" do
      confirm_workweek(today, pay_schedule: { frequency: "weekly" })

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("A workweek-only confirmation cannot include payroll schedule changes.")
    end
  end

  it "rejects a cutoff that is not exactly seven calendar days" do
    put "/api/v1/admin/pay_schedule_settings", params: {
      pay_schedule_settings: {
        effective_on: "2026-08-10",
        pay_schedule: {
          frequency: "semimonthly",
          period_rule: "semimonthly",
          pay_date_rule: "manual",
          payroll_cutoff_days_before: 6,
          payroll_cutoff_at_minutes: 1_020,
          timezone: "Pacific/Guam",
          notes: "Confirmed by client"
        },
        workweek: {
          starts_on_weekday: 0,
          starts_at_minutes: 0,
          timezone: "Pacific/Guam",
          notes: "Confirmed by client"
        }
      }
    }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("errors")).to include(/Payroll cutoff days before is not included/)
    expect(company.company_pay_schedules).to be_empty
  end

  it "rejects non-midnight workweeks without closing the current configuration" do
    current_schedule = company.company_pay_schedules.create!(
      frequency: "biweekly",
      period_rule: "manual",
      pay_date_rule: "manual",
      timezone: "Pacific/Guam",
      source: "legacy_system_default",
      confirmation_status: "needs_confirmation",
      effective_on: Date.new(2026, 1, 1)
    )
    current_workweek = company.company_workweeks.create!(
      starts_on_weekday: 0,
      starts_at_minutes: 0,
      timezone: "Pacific/Guam",
      source: "legacy_system_default",
      confirmation_status: "needs_confirmation",
      effective_on: Date.new(2026, 1, 1)
    )

    put "/api/v1/admin/pay_schedule_settings", params: {
      pay_schedule_settings: {
        effective_on: "2026-08-10",
        pay_schedule: {
          frequency: "biweekly",
          period_rule: "manual",
          pay_date_rule: "manual",
          timezone: "Pacific/Guam",
          notes: "Confirmed by client"
        },
        workweek: {
          starts_on_weekday: 1,
          starts_at_minutes: 480,
          timezone: "Pacific/Guam",
          notes: "Confirmed by client"
        }
      }
    }

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("errors").join(" ")).to match(/must be midnight/)
    expect(current_schedule.reload.ends_on).to be_nil
    expect(current_workweek.reload.ends_on).to be_nil
    expect(company.company_workweeks.count).to eq(1)
  end

  it "replaces a legacy non-midnight workweek with a supported midnight configuration" do
    company.company_pay_schedules.create!(
      frequency: "biweekly",
      period_rule: "manual",
      pay_date_rule: "manual",
      timezone: "Pacific/Guam",
      source: "legacy_system_default",
      confirmation_status: "needs_confirmation",
      effective_on: Date.new(2026, 1, 1)
    )
    legacy_workweek = company.company_workweeks.create!(
      starts_on_weekday: 0,
      starts_at_minutes: 0,
      timezone: "Pacific/Guam",
      source: "legacy_system_default",
      confirmation_status: "needs_confirmation",
      effective_on: Date.new(2026, 1, 1)
    )
    legacy_workweek.update_column(:starts_at_minutes, 480)

    put "/api/v1/admin/pay_schedule_settings", params: {
      pay_schedule_settings: {
        effective_on: "2026-08-10",
        pay_schedule: {
          frequency: "biweekly",
          period_rule: "manual",
          pay_date_rule: "manual",
          timezone: "Pacific/Guam",
          notes: "Confirmed replacement schedule"
        },
        workweek: {
          starts_on_weekday: 1,
          starts_at_minutes: 0,
          timezone: "Pacific/Guam",
          notes: "Confirmed midnight replacement"
        }
      }
    }

    expect(response).to have_http_status(:ok)
    expect(legacy_workweek.reload.ends_on).to eq(Date.new(2026, 8, 9))
    expect(company.company_workweeks.find_by!(ends_on: nil)).to have_attributes(
      starts_on_weekday: 1,
      starts_at_minutes: 0,
      confirmation_status: "confirmed"
    )
  end

  it "keeps a future-effective configuration from becoming current early" do
    allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController)
      .to receive(:configuration_date).and_return(Date.new(2026, 8, 3))
    company.company_pay_schedules.create!(
      frequency: "biweekly",
      period_rule: "manual",
      pay_date_rule: "manual",
      timezone: "Pacific/Guam",
      source: "legacy_system_default",
      confirmation_status: "needs_confirmation",
      effective_on: Date.new(2026, 1, 1),
      ends_on: Date.new(2026, 8, 9)
    )
    company.company_pay_schedules.create!(
      frequency: "semimonthly",
      period_rule: "semimonthly",
      pay_date_rule: "manual",
      timezone: "Pacific/Guam",
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      confirmed_by: admin_user,
      confirmed_at: Time.current,
      notes: "Confirmed for August 10",
      effective_on: Date.new(2026, 8, 10)
    )
    company.company_workweeks.create!(
      starts_on_weekday: 0,
      starts_at_minutes: 0,
      timezone: "Pacific/Guam",
      source: "legacy_system_default",
      confirmation_status: "needs_confirmation",
      effective_on: Date.new(2026, 1, 1),
      ends_on: Date.new(2026, 8, 9)
    )
    company.company_workweeks.create!(
      starts_on_weekday: 1,
      starts_at_minutes: 0,
      timezone: "Pacific/Guam",
      source: "operator_confirmed",
      confirmation_status: "confirmed",
      confirmed_by: admin_user,
      confirmed_at: Time.current,
      notes: "Confirmed for August 10",
      effective_on: Date.new(2026, 8, 10)
    )

    get "/api/v1/admin/pay_schedule_settings"

    settings = response.parsed_body.fetch("pay_schedule_settings")
    expect(settings.dig("pay_schedule", "period_rule")).to eq("manual")
    expect(settings.dig("workweek", "starts_on_weekday")).to eq(0)
  end
  context "with a payday exception" do
    let(:reason) { "Temporary employer funding schedule" }
    let(:effective_on) { PayrollBusinessClock.today + 1 }
    let(:end_date) { effective_on + 13 }

    def submit_exception(offset: 9, explanation: reason)
      put "/api/v1/admin/pay_schedule_settings", params: {
        pay_schedule_settings: {
          effective_on: effective_on.iso8601,
          pay_schedule: { frequency: "biweekly", period_rule: "manual", pay_date_rule: "days_after_period_end",
            pay_date_offset_days: offset, timezone: "Pacific/Guam", notes: "Confirmed by employer",
            payday_exception_reason: explanation, payday_exception_ends_on: end_date.iso8601,
            confirmed_by_id: 0, confirmed_at: "2000-01-01" },
          workweek: { starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", notes: "Confirmed by employer" }
        }
      }, as: :json
    end

    it "refuses an exception from an ordinary administrator" do
      submit_exception
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors").join).to include("super admin")
      expect(company.company_pay_schedules).to be_empty
    end

    context "as a super admin" do
      let(:admin_user) { create(:user, company: company, role: "super_admin") }

      it "requires a written reason" do
        submit_exception(explanation: "   ")
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("errors").join).to include("exception reason is required")
      end

      it "records the approver, approval time and reason, then still warns on affected payroll" do
        submit_exception
        expect(response).to have_http_status(:ok), response.body
        schedule = company.company_pay_schedules.sole
        expect(schedule).to have_attributes(confirmed_by: admin_user, payday_exception_reason: reason, payday_exception_ends_on: end_date)
        expect(schedule.confirmed_at).to be_within(5.seconds).of(Time.current)
        audit = AuditLog.find_by!(company_id: company.id, action: "approve_payday_exception", record_id: schedule.id)
        expect(audit.metadata).to include("reason" => reason, "offset_days" => 9)
        get "/api/v1/admin/pay_schedule_settings"
        expect(response.parsed_body.dig("pay_schedule_settings", "upcoming_pay_schedule", "payday_exception_reason")).to eq(reason)
        period = create(:pay_period, company: company, start_date: effective_on, end_date: end_date, pay_date: end_date + 9)
        expect(PayrollWageWarnings.new(period).warnings).to contain_exactly(include(code: "late_payday", message: /#{reason}/))
      end

      it "blocks new periods ending past the exception date even if they start before it" do
        submit_exception
        period = build(:pay_period, company: company, start_date: effective_on, end_date: end_date + 1, pay_date: end_date + 10)
        expect(period).not_to be_valid
        expect(period.errors[:base].join).to include("payday exception has expired")
      end
    end

    it "gives a clear error for a same-day AIRE payday" do
      create(:time_tracking_source, company: company, source_type: "aire_services")
      submit_exception(offset: 0)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("at least two days")
    end
  end

  describe "overtime threshold configuration, preservation, validation, and audit logging" do
    let(:today) { Date.new(2026, 8, 3) }

    before do
      allow(PayrollBusinessClock).to receive(:today).and_return(today)
      allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController)
        .to receive(:configuration_date).and_return(today)
      company.company_pay_schedules.create!(
        frequency: "biweekly",
        period_rule: "manual",
        pay_date_rule: "manual",
        timezone: "Pacific/Guam",
        source: "legacy_system_default",
        confirmation_status: "needs_confirmation",
        effective_on: Date.new(2026, 1, 1)
      )
      @initial_workweek = company.company_workweeks.create!(
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        weekly_overtime_threshold_hours: 36.0,
        daily_overtime_threshold_hours: 8.0,
        source: "legacy_system_default",
        confirmation_status: "needs_confirmation",
        effective_on: Date.new(2026, 1, 1)
      )
    end

    def full_schedule_payload(effective_on:, workweek: {})
      {
        pay_schedule_settings: {
          effective_on: effective_on.iso8601,
          pay_schedule: {
            frequency: "biweekly",
            period_rule: "manual",
            pay_date_rule: "manual",
            timezone: "Pacific/Guam",
            notes: "Confirmed schedule update"
          },
          workweek: {
            starts_on_weekday: 0,
            starts_at_minutes: 0,
            timezone: "Pacific/Guam",
            notes: "Confirmed workweek update"
          }.merge(workweek)
        }
      }
    end

    it "preserves existing thresholds when omitted from a routine save and serializes them" do
      get "/api/v1/admin/pay_schedule_settings"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("pay_schedule_settings", "workweek")).to include(
        "weekly_overtime_threshold_hours" => 36.0,
        "daily_overtime_threshold_hours" => 8.0
      )

      # Routine save omits weekly_overtime_threshold_hours and daily_overtime_threshold_hours
      put "/api/v1/admin/pay_schedule_settings", params: full_schedule_payload(effective_on: Date.new(2026, 8, 5)), as: :json
      expect(response).to have_http_status(:ok), response.body

      latest_ww = company.company_workweeks.find_by!(ends_on: nil)
      expect(latest_ww.weekly_overtime_threshold_hours).to eq(36.0.to_d)
      expect(latest_ww.daily_overtime_threshold_hours).to eq(8.0.to_d)
      expect(response.parsed_body.dig("pay_schedule_settings", "workweek")).to include(
        "weekly_overtime_threshold_hours" => 36.0,
        "daily_overtime_threshold_hours" => 8.0
      )

      audit = AuditLog.find_by!(company_id: company.id, action: "update_company_workweek", record_id: latest_ww.id)
      expect(audit.metadata).to include(
        "previous_weekly_overtime_threshold_hours" => 36.0,
        "weekly_overtime_threshold_hours" => 36.0,
        "previous_daily_overtime_threshold_hours" => 8.0,
        "daily_overtime_threshold_hours" => 8.0
      )
    end

    it "rejects threshold changes on workweek_only confirmation, mid-week dates, and weekly > 40" do
      # 1. Confirm-only refuses threshold change
      put "/api/v1/admin/pay_schedule_settings", params: {
        pay_schedule_settings: {
          effective_on: Date.new(2026, 8, 2).iso8601,
          workweek_only: true,
          workweek: {
            starts_on_weekday: 0,
            starts_at_minutes: 0,
            timezone: "Pacific/Guam",
            weekly_overtime_threshold_hours: 40.0,
            daily_overtime_threshold_hours: nil,
            notes: "Attempted threshold change on confirm-only"
          }
        }
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("full schedule change to update overtime thresholds")

      # 2. Full schedule change refuses mid-week threshold change (2026-08-05 is Wednesday, workweek starts Sunday)
      put "/api/v1/admin/pay_schedule_settings",
        params: full_schedule_payload(
          effective_on: Date.new(2026, 8, 5),
          workweek: { weekly_overtime_threshold_hours: 40.0, daily_overtime_threshold_hours: nil }
        ),
        as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("workweek start date")

      # 3. Weekly > 40 is rejected with 422 even on a workweek start date (2026-08-09 is Sunday)
      put "/api/v1/admin/pay_schedule_settings",
        params: full_schedule_payload(
          effective_on: Date.new(2026, 8, 9),
          workweek: { weekly_overtime_threshold_hours: 45.0, daily_overtime_threshold_hours: 8.0 }
        ),
        as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors").join(" ")).to match(/must be less than or equal to 40/)

      # 4. Valid threshold change on workweek start date (Sunday 2026-08-09) succeeds and audits old & new thresholds
      put "/api/v1/admin/pay_schedule_settings",
        params: full_schedule_payload(
          effective_on: Date.new(2026, 8, 9),
          workweek: { weekly_overtime_threshold_hours: 40.0, daily_overtime_threshold_hours: nil }
        ),
        as: :json
      expect(response).to have_http_status(:ok), response.body

      updated_ww = company.company_workweeks.find_by!(ends_on: nil)
      expect(updated_ww.weekly_overtime_threshold_hours).to eq(40.0.to_d)
      expect(updated_ww.daily_overtime_threshold_hours).to be_nil
      audit = AuditLog.find_by!(company_id: company.id, action: "update_company_workweek", record_id: updated_ww.id)
      expect(audit.metadata).to include(
        "previous_weekly_overtime_threshold_hours" => 36.0,
        "weekly_overtime_threshold_hours" => 40.0,
        "previous_daily_overtime_threshold_hours" => 8.0,
        "daily_overtime_threshold_hours" => nil
      )
    end

    it "preserves omitted thresholds on confirm_workweek_only and records them in audit metadata" do
      put "/api/v1/admin/pay_schedule_settings", params: {
        pay_schedule_settings: {
          effective_on: Date.new(2026, 8, 2).iso8601,
          workweek_only: true,
          workweek: {
            starts_on_weekday: 0,
            starts_at_minutes: 0,
            timezone: "Pacific/Guam",
            notes: "Confirmed existing thresholds"
          }
        }
      }, as: :json
      expect(response).to have_http_status(:ok), response.body

      confirmed_ww = CompanyWorkweek.for_date(company.id, Date.new(2026, 8, 2))
      expect(confirmed_ww.weekly_overtime_threshold_hours).to eq(36.0.to_d)
      expect(confirmed_ww.daily_overtime_threshold_hours).to eq(8.0.to_d)
      audit = AuditLog.find_by!(company_id: company.id, action: "confirm_company_workweek", record_id: confirmed_ww.id)
      expect(audit.metadata).to include(
        "previous_weekly_overtime_threshold_hours" => 36.0,
        "weekly_overtime_threshold_hours" => 36.0,
        "previous_daily_overtime_threshold_hours" => 8.0,
        "daily_overtime_threshold_hours" => 8.0
      )
    end
  end

  describe "semimonthly_nth_weekdays settings, holiday rule, suggested_period, and open_calculated_history_runs" do
    let(:company) { create(:company, pay_frequency: "semimonthly", payday_rule_baseline: "no_shift") }
    let(:today) { Date.new(2026, 4, 29) } # 5th Wednesday of April 2026

    before do
      allow(PayrollBusinessClock).to receive(:today).and_return(today)
      allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController)
        .to receive(:configuration_date).and_return(today)
    end

    it "confirms semimonthly_nth_weekdays with next_business_day, versions later edits, returns suggested_period, open_calculated_history_runs, payday_calendar, and payday_proposal" do
      # Seed one uncommitted calculated run, one retired_history run, and one committed run
      open_calc = create(:pay_period, company: company, status: "calculated", committed_at: nil,
        start_date: Date.new(2026, 3, 26), end_date: Date.new(2026, 4, 8), pay_date: Date.new(2026, 4, 8))
      retired = create(:pay_period, company: company, status: "calculated", committed_at: nil,
        start_date: Date.new(2026, 3, 12), end_date: Date.new(2026, 3, 25), pay_date: Date.new(2026, 3, 25))
      batch = create(:historical_import_batch, company: company, status: "locked", locked_at: Time.current)
      retired.update_columns(status: "retired_history", retired_to_historical_import_batch_id: batch.id)
      create(:pay_period, :committed, company: company,
        start_date: Date.new(2026, 2, 26), end_date: Date.new(2026, 3, 11), pay_date: Date.new(2026, 3, 11))

      # Confirm 2nd & 4th Wednesday, lag 0, effective 2026-04-09, with next_business_day holiday rule
      put "/api/v1/admin/pay_schedule_settings", params: {
        pay_schedule_settings: {
          effective_on: "2026-04-09",
          payday_non_business_day_rule: "next_business_day",
          operating_profile_lock_version: 0,
          pay_schedule: {
            frequency: "semimonthly",
            period_rule: "semimonthly_nth_weekdays",
            semimonthly_weekday: 3,
            semimonthly_first_ordinal: 2,
            semimonthly_second_ordinal: 4,
            pay_date_rule: "days_after_period_end",
            pay_date_offset_days: 0,
            timezone: "Pacific/Guam",
            notes: "Confirmed synthetic 2nd & 4th Wednesday schedule"
          },
          workweek: {
            starts_on_weekday: 4,
            starts_at_minutes: 0,
            timezone: "Pacific/Guam",
            notes: "Confirmed Thursday workweek"
          }
        }
      }, as: :json

      expect(response).to have_http_status(:ok), response.body
      settings = response.parsed_body.fetch("pay_schedule_settings")
      expect(settings.fetch("pay_schedule")).to include(
        "period_rule" => "semimonthly_nth_weekdays",
        "semimonthly_weekday" => 3,
        "semimonthly_first_ordinal" => 2,
        "semimonthly_second_ordinal" => 4,
        "pay_date_offset_days" => 0
      )
      expect(settings.fetch("payday_rule")).to include("rule" => "next_business_day")
      expect(settings.fetch("operating_profile_lock_version")).to eq(1)
      # Today is 5th Wednesday Apr 29 -> suggested_period jumps into the 21-day Apr 23..May 13 period
      expect(settings.fetch("suggested_period")).to eq(
        "start_date" => "2026-04-23",
        "end_date" => "2026-05-13",
        "pay_date" => "2026-05-13"
      )
      expect(settings.fetch("open_calculated_history_runs")).to eq([
        { "id" => open_calc.id, "start_date" => "2026-03-26", "end_date" => "2026-04-08", "pay_date" => "2026-04-08" }
      ])

      # Payday calendar returns 24 dates for 2026
      get "/api/v1/admin/pay_schedule_settings/payday_calendar", params: { year: 2026 }
      expect(response).to have_http_status(:ok), response.body
      calendar = response.parsed_body.fetch("payday_calendar")
      expect(calendar.fetch("count")).to eq(24)
      expect(calendar.fetch("flags")).to eq([])

      # Payday proposal for Veterans Day (Wed Nov 11, 2026) auto-shifts to Thu Nov 12 under next_business_day
      get "/api/v1/admin/pay_schedule_settings/payday_proposal",
        params: { start_date: "2026-10-29", end_date: "2026-11-11" }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("payday_decision")).to include(
        "scheduled_on" => "2026-11-11",
        "pay_on" => "2026-11-12",
        "status" => "shifted"
      )

      # Stale lock_version returns 409 Conflict and rolls back the schedule edit
      put "/api/v1/admin/pay_schedule_settings", params: {
        pay_schedule_settings: {
          effective_on: "2026-04-18",
          payday_non_business_day_rule: "keep_in_calendar_year",
          operating_profile_lock_version: 0,
          pay_schedule: {
            frequency: "semimonthly",
            period_rule: "semimonthly_nth_weekdays",
            semimonthly_weekday: 5,
            semimonthly_first_ordinal: 1,
            semimonthly_second_ordinal: 3,
            pay_date_rule: "days_after_period_end",
            pay_date_offset_days: 0,
            timezone: "Pacific/Guam",
            notes: "Should fail with stale lock version"
          },
          workweek: {
            starts_on_weekday: 4,
            starts_at_minutes: 0,
            timezone: "Pacific/Guam",
            notes: "Should fail with stale lock version"
          }
        }
      }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(company.company_pay_schedules.count).to eq(1)

      # Valid later edit closes the prior schedule & profile and creates new versions
      put "/api/v1/admin/pay_schedule_settings", params: {
        pay_schedule_settings: {
          effective_on: "2026-04-25",
          payday_non_business_day_rule: "keep_in_calendar_year",
          operating_profile_lock_version: 1,
          pay_schedule: {
            frequency: "semimonthly",
            period_rule: "semimonthly_nth_weekdays",
            semimonthly_weekday: 5,
            semimonthly_first_ordinal: 2,
            semimonthly_second_ordinal: -1,
            pay_date_rule: "days_after_period_end",
            pay_date_offset_days: 0,
            timezone: "Pacific/Guam",
            notes: "Updated to 2nd and last Friday"
          },
          workweek: {
            starts_on_weekday: 4,
            starts_at_minutes: 0,
            timezone: "Pacific/Guam",
            notes: "Updated workweek confirmation"
          }
        }
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(company.company_pay_schedules.order(:effective_on).first.ends_on).to eq(Date.new(2026, 4, 24))
      expect(company.company_pay_schedules.find_by!(ends_on: nil)).to have_attributes(
        semimonthly_weekday: 5,
        semimonthly_first_ordinal: 2,
        semimonthly_second_ordinal: -1
      )
      expect(response.parsed_body.dig("pay_schedule_settings", "payday_rule", "rule")).to eq("keep_in_calendar_year")
      expect(response.parsed_body.dig("pay_schedule_settings", "operating_profile_lock_version")).to eq(2)
    end

    it "never suggests a period starting before effective_on and agrees with PayrollSubmissions::Catalog" do
      dec9 = Date.new(2026, 12, 9)
      allow(PayrollBusinessClock).to receive(:today).and_return(dec9)
      allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController)
        .to receive(:configuration_date).and_return(dec9)

      # Simulate a schedule whose effective_on (Dec 15) falls mid-period (Dec 10..Dec 23)
      schedule = company.company_pay_schedules.create!(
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
        confirmed_by: admin_user,
        confirmed_at: Time.current,
        notes: "Synthetic mid-period effective schedule",
        effective_on: Date.new(2026, 12, 15)
      )

      catalog_entry = PayrollSubmissions::Catalog.new(company: company, today: dec9)
        .next_scheduled_entry(on_or_after: schedule.effective_on)
      expect(catalog_entry).to have_attributes(
        start_date: Date.new(2026, 12, 24),
        end_date: Date.new(2027, 1, 13),
        pay_date: Date.new(2027, 1, 13)
      )

      # On effective_on (2026-12-15), GET show must step past Dec 10..Dec 23 to Dec 24..Jan 13
      allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 12, 15))
      allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController)
        .to receive(:configuration_date).and_return(Date.new(2026, 12, 15))

      get "/api/v1/admin/pay_schedule_settings"
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("pay_schedule_settings", "suggested_period")).to eq(
        "start_date" => "2026-12-24",
        "end_date" => "2027-01-13",
        "pay_date" => "2027-01-13"
      )
    end

    it "refuses a semimonthly_nth_weekdays update whose effective_on is not an on-grid period start" do
      put "/api/v1/admin/pay_schedule_settings", params: {
        pay_schedule_settings: {
          effective_on: "2026-12-15",
          payday_non_business_day_rule: "next_business_day",
          operating_profile_lock_version: 0,
          pay_schedule: {
            frequency: "semimonthly",
            period_rule: "semimonthly_nth_weekdays",
            semimonthly_weekday: 3,
            semimonthly_first_ordinal: 2,
            semimonthly_second_ordinal: 4,
            pay_date_rule: "days_after_period_end",
            pay_date_offset_days: 0,
            timezone: "Pacific/Guam",
            notes: "Off-grid effective date should be refused"
          },
          workweek: {
            starts_on_weekday: 4,
            starts_at_minutes: 0,
            timezone: "Pacific/Guam",
            notes: "Confirmed Thursday workweek"
          }
        }
      }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq(
        "Start this schedule on the first day of a pay period (for example Thu Dec 10, 2026 or Thu Dec 24, 2026)."
      )
      expect(company.company_pay_schedules).to be_empty
    end

    it "keeps payday_rule scoped to today for non-nth-weekday schedules with a queued future rule" do
      allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 8, 3))
      allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController)
        .to receive(:configuration_date).and_return(Date.new(2026, 8, 3))

      ClientOperatingProfiles::UpdateService.new(
        company: company,
        actor: admin_user,
        effective_on: "2026-08-10",
        changes: { PaydayRule::RULE_SETTING => "next_business_day" },
        reason: "Future holiday rule",
        lock_version: 0
      ).call

      put "/api/v1/admin/pay_schedule_settings", params: {
        pay_schedule_settings: {
          effective_on: "2026-08-10",
          pay_schedule: {
            frequency: "semimonthly",
            period_rule: "semimonthly",
            pay_date_rule: "days_after_period_end",
            pay_date_offset_days: 5,
            timezone: "Pacific/Guam",
            notes: "Classic semimonthly schedule"
          },
          workweek: {
            starts_on_weekday: 0,
            starts_at_minutes: 0,
            timezone: "Pacific/Guam",
            notes: "Confirmed workweek"
          }
        }
      }, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("pay_schedule_settings", "payday_rule", "rule")).to eq("no_shift")
    end

    it "returns payday_rule_at_effective_on for a queued future rule while keeping payday_rule scoped to today, and lets an explicit no_shift override the queued rule" do
      allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 8, 3))
      allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController)
        .to receive(:configuration_date).and_return(Date.new(2026, 8, 3))

      ClientOperatingProfiles::UpdateService.new(
        company: company,
        actor: admin_user,
        effective_on: "2026-08-10",
        changes: { PaydayRule::RULE_SETTING => "next_business_day" },
        reason: "Future holiday rule",
        lock_version: 0
      ).call

      get "/api/v1/admin/pay_schedule_settings"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("pay_schedule_settings", "payday_rule", "rule")).to eq("no_shift")
      expect(response.parsed_body.dig("pay_schedule_settings", "payday_rule_at_effective_on")).to be_nil

      get "/api/v1/admin/pay_schedule_settings", params: { effective_on: "2026-08-10" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("pay_schedule_settings", "payday_rule", "rule")).to eq("no_shift")
      expect(response.parsed_body.dig("pay_schedule_settings", "payday_rule_at_effective_on", "rule")).to eq("next_business_day")
      lock_version = response.parsed_body.dig("pay_schedule_settings", "operating_profile_lock_version")

      put "/api/v1/admin/pay_schedule_settings", params: {
        pay_schedule_settings: {
          effective_on: "2026-08-10",
          payday_non_business_day_rule: "no_shift",
          operating_profile_lock_version: lock_version,
          pay_schedule: {
            frequency: "semimonthly",
            period_rule: "semimonthly",
            pay_date_rule: "days_after_period_end",
            pay_date_offset_days: 5,
            timezone: "Pacific/Guam",
            notes: "Keep scheduled date on Aug 10"
          },
          workweek: {
            starts_on_weekday: 0,
            starts_at_minutes: 0,
            timezone: "Pacific/Guam",
            notes: "Confirmed workweek"
          }
        }
      }, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(PaydayRule.settings_for(company, on: Date.new(2026, 8, 10)).first).to eq("no_shift")
    end

    it "filters open_calculated_history_runs server-side by schedule effective_on or preview effective_on and company" do
      other_company = create(:company, pay_frequency: "semimonthly")
      before_run = create(:pay_period, company: company, status: "calculated", committed_at: nil,
        start_date: Date.new(2026, 3, 26), end_date: Date.new(2026, 4, 8), pay_date: Date.new(2026, 4, 8))
      on_effective_run = create(:pay_period, company: company, status: "calculated", committed_at: nil,
        start_date: Date.new(2026, 4, 9), end_date: Date.new(2026, 4, 22), pay_date: Date.new(2026, 4, 22))
      create(:pay_period, company: other_company, status: "calculated", committed_at: nil,
        start_date: Date.new(2026, 3, 26), end_date: Date.new(2026, 4, 8), pay_date: Date.new(2026, 4, 8))

      company.company_pay_schedules.create!(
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
        confirmed_by: admin_user,
        confirmed_at: Time.current,
        notes: "Confirmed schedule",
        effective_on: Date.new(2026, 4, 9)
      )

      # Default show uses schedule.effective_on (2026-04-09): excludes on_effective_run and other_company
      get "/api/v1/admin/pay_schedule_settings"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("pay_schedule_settings", "open_calculated_history_runs").map { |r| r.fetch("id") })
        .to eq([ before_run.id ])

      # Previewing a later pending effective_on includes runs starting before that preview date
      get "/api/v1/admin/pay_schedule_settings", params: { effective_on: "2026-04-23" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("pay_schedule_settings", "open_calculated_history_runs").map { |r| r.fetch("id") })
        .to eq([ before_run.id, on_effective_run.id ])

      # Invalid preview effective_on returns 422
      get "/api/v1/admin/pay_schedule_settings", params: { effective_on: "not-a-date" }
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "lets a plain accountant read show, payday_calendar, and payday_proposal but returns 403 on update" do
      company.company_pay_schedules.create!(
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
        confirmed_by: admin_user,
        confirmed_at: Time.current,
        notes: "Confirmed synthetic schedule",
        effective_on: Date.new(2026, 1, 1)
      )
      accountant = create(:user, company: company, organization: company.organization, role: "accountant")
      allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController)
        .to receive(:current_user).and_return(accountant)

      get "/api/v1/admin/pay_schedule_settings"
      expect(response).to have_http_status(:ok)

      get "/api/v1/admin/pay_schedule_settings/payday_calendar", params: { year: 2026 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("payday_calendar", "count")).to eq(24)

      get "/api/v1/admin/pay_schedule_settings/payday_proposal",
        params: { start_date: "2026-04-23", end_date: "2026-05-13" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("payday_decision", "pay_on")).to eq("2026-05-13")

      put "/api/v1/admin/pay_schedule_settings", params: { pay_schedule_settings: { effective_on: "2026-05-01" } }, as: :json
      expect(response).to have_http_status(:forbidden)
    end
  end
end
