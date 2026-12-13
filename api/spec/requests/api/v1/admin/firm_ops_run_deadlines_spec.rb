# frozen_string_literal: true

require "rails_helper"

RSpec.describe "C-01 firm run deadlines", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, pay_frequency: "biweekly") }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin") }
  let(:accountant) { create(:user, company: company, organization: organization, role: "accountant") }
  let!(:schedule) do
    company.company_pay_schedules.create!(frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
      period_anchor_date: Date.new(2026, 11, 1), pay_date_rule: "days_after_period_end", pay_date_offset_days: 6,
      timezone: "Pacific/Guam", effective_on: Date.new(2026, 11, 1))
  end

  around { |example| travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 7, 9)) { example.run } }

  def turn_on_firm_ops!
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin)
  end

  describe "pay schedule settings" do
    let(:user) { admin }

    before do
      allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController).to receive(:current_company).and_return(company)
      allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController).to receive(:current_user) { User.find(user.id) }
    end

    def save_schedule(**offsets)
      put "/api/v1/admin/pay_schedule_settings", params: {
        pay_schedule_settings: {
          effective_on: "2026-12-13",
          pay_schedule: {
            frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0, period_anchor_date: "2026-11-01",
            pay_date_rule: "days_after_period_end", pay_date_offset_days: 6, payroll_cutoff_days_before: 7,
            time_tracking_cutoff_rule: "before_pay_date", time_tracking_cutoff_days: 5, payroll_cutoff_at_minutes: 1020,
            timezone: "Pacific/Guam", notes: "Confirmed by client", **offsets
          },
          workweek: { starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", notes: "Confirmed by client" }
        }
      }, as: :json
    end

    it "shows no firm schedule and refuses offsets while payroll.firm_ops is off" do
      get "/api/v1/admin/pay_schedule_settings"
      settings = response.parsed_body.fetch("pay_schedule_settings")
      expect(settings).to include("firm_ops_enabled" => false, "next_firm_schedule" => nil)
      expect(settings.fetch("firm_deadline_defaults")).to eq(
        "client_files_due_days_before_payday" => 4, "client_approval_due_days_before_payday" => 2, "max_days_before_payday" => 31
      )

      save_schedule(client_files_due_days_before_payday: 5)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq(CompanyPayScheduleChangeService::FIRM_OPS_OFF_ERROR)

      # An ordinary schedule change without offsets still works unchanged.
      save_schedule
      expect(response).to have_http_status(:ok), response.body
      expect(company.company_pay_schedules.order(:effective_on).last)
        .to have_attributes(payroll_cutoff_days_before: 7, client_files_due_days_before_payday: nil, client_approval_due_days_before_payday: nil)
    end

    it "previews the next cycle's firm dates and saves offsets that carry forward" do
      turn_on_firm_ops!
      get "/api/v1/admin/pay_schedule_settings"
      settings = response.parsed_body.fetch("pay_schedule_settings")
      expect(settings.fetch("firm_ops_enabled")).to be(true)
      expect(settings.fetch("next_firm_schedule")).to include("start_date" => "2026-11-29", "end_date" => "2026-12-12",
        "files_due_on" => "2026-12-14", "approval_due_on" => "2026-12-16", "pay_date" => "2026-12-18", "warnings" => [])

      save_schedule(client_files_due_days_before_payday: 2, client_approval_due_days_before_payday: 3)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(company.company_pay_schedules.count).to eq(1)

      save_schedule(client_files_due_days_before_payday: 5, client_approval_due_days_before_payday: "3")
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("pay_schedule_settings", "pay_schedule"))
        .to include("client_files_due_days_before_payday" => 5, "client_approval_due_days_before_payday" => 3, "payroll_cutoff_days_before" => 7)
    end

    it "carries offsets forward to a new schedule version that doesn't send them" do
      turn_on_firm_ops!
      schedule.update!(client_files_due_days_before_payday: 6, client_approval_due_days_before_payday: 1)
      save_schedule
      expect(response).to have_http_status(:ok), response.body
      expect(company.company_pay_schedules.order(:effective_on).last)
        .to have_attributes(effective_on: Date.new(2026, 12, 13), client_files_due_days_before_payday: 6, client_approval_due_days_before_payday: 1)
    end

    it "keeps saved offsets when payroll.firm_ops is later turned off" do
      schedule.update!(client_files_due_days_before_payday: 6, client_approval_due_days_before_payday: 1)
      save_schedule(client_files_due_days_before_payday: 6, client_approval_due_days_before_payday: 1)
      expect(response).to have_http_status(:ok), response.body
      expect(company.company_pay_schedules.order(:effective_on).last).to have_attributes(client_files_due_days_before_payday: 6)
    end

    it "requires client configuration access to change offsets" do
      turn_on_firm_ops!
      allow_any_instance_of(Api::V1::Admin::PayScheduleSettingsController).to receive(:current_user) { User.find(accountant.id) }
      save_schedule(client_files_due_days_before_payday: 5)
      expect(response).to have_http_status(:forbidden)
      expect(schedule.reload.client_files_due_days_before_payday).to be_nil
    end
  end

  describe "per-period overrides" do
    let(:ref) { "2026-11-29_2026-12-12" }

    before do
      [ Api::V1::Admin::PayrollSubmissionPeriodsController ].each { |controller| stub_portal_user(controller, admin, company) }
      create(:company_assignment, user: admin, company: company)
    end

    def summary
      get "/api/v1/admin/payroll_submission_periods"
      response.parsed_body.fetch("data").find { |row| row.fetch("ref") == ref || row.fetch("start_date") == "2026-11-29" }
    end

    it "lists firm dates only while payroll.firm_ops is on and refuses overrides while off" do
      expect(summary).not_to have_key("firm_schedule")
      patch "/api/v1/admin/payroll_submission_periods/#{ref}/firm_deadlines", params: { files_due_on: "2026-12-15" }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(PayrollSubmissionPeriod.where(company: company)).to be_empty

      turn_on_firm_ops!
      expect(summary.fetch("firm_schedule")).to include("files_due_on" => "2026-12-14", "approval_due_on" => "2026-12-16",
        "pay_date" => "2026-12-18", "files_due_overridden" => false)
    end

    it "saves, audits and clears ordered overrides" do
      turn_on_firm_ops!
      patch "/api/v1/admin/payroll_submission_periods/#{ref}/firm_deadlines",
        params: { files_due_on: "2026-12-15", approval_due_on: "2026-12-17" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "firm_schedule")).to include("files_due_on" => "2026-12-15",
        "approval_due_on" => "2026-12-17", "files_due_overridden" => true, "approval_due_overridden" => true)
      period = PayrollSubmissionPeriod.find_by!(company: company, start_date: Date.new(2026, 11, 29))
      expect(AuditLog.find_by!(action: "payroll_submission_period#firm_deadlines", record_id: period.id).metadata)
        .to include("after" => { "files_due_on" => "2026-12-15", "approval_due_on" => "2026-12-17", "pay_date" => "2026-12-18" })

      # Partial PATCH preserves unspecified override instead of clearing it
      patch "/api/v1/admin/payroll_submission_periods/#{period.id}/firm_deadlines",
        params: { files_due_on: "2026-12-14" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(period.reload).to have_attributes(files_due_on: Date.new(2026, 12, 14), approval_due_on: Date.new(2026, 12, 17))

      patch "/api/v1/admin/payroll_submission_periods/#{period.id}/firm_deadlines",
        params: { files_due_on: "2026-12-11" }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("Files due can't be before the period ends")

      patch "/api/v1/admin/payroll_submission_periods/#{period.id}/firm_deadlines",
        params: { files_due_on: "2026-12-17", approval_due_on: "2026-12-16" }, as: :json
      expect(response.parsed_body.fetch("error")).to eq("Approve by can't be before files are due")

      patch "/api/v1/admin/payroll_submission_periods/#{period.id}/firm_deadlines",
        params: { files_due_on: "Dec 15" }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      patch "/api/v1/admin/payroll_submission_periods/#{period.id}/firm_deadlines",
        params: { files_due_on: "", approval_due_on: "" }, as: :json
      expect(response).to have_http_status(:ok)
      expect(period.reload).to have_attributes(files_due_on: nil, approval_due_on: nil)

      # If live payday later moves earlier than an untouched saved files_due_on override,
      # updating approval_due_on clamps the stale files_due_on cleanly instead of failing.
      patch "/api/v1/admin/payroll_submission_periods/#{period.id}/firm_deadlines",
        params: { files_due_on: "2026-12-16" }, as: :json
      expect(response).to have_http_status(:ok)
      create(:pay_period, company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 15), status: "draft")
      patch "/api/v1/admin/payroll_submission_periods/#{period.id}/firm_deadlines",
        params: { approval_due_on: "2026-12-15" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(period.reload).to have_attributes(
        pay_date: Date.new(2026, 12, 15),
        files_due_on: Date.new(2026, 12, 15),
        approval_due_on: Date.new(2026, 12, 15)
      )
    end

    it "requires client configuration access" do
      turn_on_firm_ops!
      create(:company_assignment, user: accountant, company: company)
      stub_portal_user(Api::V1::Admin::PayrollSubmissionPeriodsController, accountant, company)
      patch "/api/v1/admin/payroll_submission_periods/#{ref}/firm_deadlines", params: { files_due_on: "2026-12-15" }, as: :json
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "reminder logs" do
    before do
      allow_any_instance_of(Api::V1::Admin::PayrollReminderConfigsController).to receive(:current_user).and_return(accountant)
      allow_any_instance_of(Api::V1::Admin::PayrollReminderConfigsController).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(Api::V1::Admin::PayrollReminderConfigsController).to receive(:current_company).and_return(company)
    end

    it "returns the send-time payday after the pay period's payday changes" do
      period = create(:pay_period, company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 18), status: "draft")
      PayrollReminderLog.create!(company: company, pay_period: period, reminder_type: "approval_due", cycle_start_date: period.start_date,
        cycle_end_date: period.end_date, scheduled_pay_date: Date.new(2026, 12, 18), recipients_snapshot: [ "boss@test.com" ], sent_at: Time.current)
      period.update!(pay_date: Date.new(2026, 12, 17))

      get "/api/v1/admin/payroll_reminder_config/logs"
      log = response.parsed_body.fetch("logs").sole
      expect(log).to include("reminder_type" => "approval_due", "scheduled_pay_date" => "2026-12-18", "expected_pay_date" => nil,
        "cycle_start_date" => "2026-11-29", "cycle_end_date" => "2026-12-12")
      expect(log.dig("pay_period", "pay_date")).to eq("2026-12-17")
    end
  end
end
