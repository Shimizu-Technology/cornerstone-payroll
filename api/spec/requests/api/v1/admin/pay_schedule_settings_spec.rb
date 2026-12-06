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
end
