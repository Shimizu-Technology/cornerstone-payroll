# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollReminderService do
  include ActiveSupport::Testing::TimeHelpers
  before { ensure_verified_test_tax_years(2024, 2026) }
  let(:company) { create(:company, name: "Test Corp", pay_frequency: "biweekly") }
  # Reminder addresses that belong to firm staff logins, so they get the full
  # email (an address with no login gets a plain copy).
  let!(:reminder_logins) do
    %w[boss@test.com acct@test.com].map { |email| create(:user, company: company, organization: company.organization, role: "admin", email: email) }
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return("re_test_key")
    allow(ENV).to receive(:[]).with("RESEND_FROM_EMAIL").and_return("payroll@test.com")
    allow(ENV).to receive(:[]).with("MAILER_FROM_EMAIL").and_return(nil)
    allow(ENV).to receive(:fetch).with("FRONTEND_URL").and_return("https://app.test.com")
  end

  describe "Guam morning reminders" do
    around { |example| travel_to(Time.utc(2026, 11, 16, 22, 31)) { example.run } }

    it "classifies yesterday as overdue and includes the last upcoming day in Guam" do
      create(:payroll_reminder_config, company: company, enabled: true, recipients: [ "boss@test.com" ],
        days_before_due: 3, send_overdue_alerts: true)
      yesterday = create(:pay_period, company: company, start_date: "2026-11-01", end_date: "2026-11-10", pay_date: "2026-11-16")
      today = create(:pay_period, company: company, start_date: "2026-11-01", end_date: "2026-11-10", pay_date: "2026-11-17")
      deadline = create(:pay_period, company: company, start_date: "2026-11-01", end_date: "2026-11-10", pay_date: "2026-11-20")
      after_deadline = create(:pay_period, company: company, start_date: "2026-11-01", end_date: "2026-11-10", pay_date: "2026-11-21")
      sent = []
      allow(Resend::Emails).to receive(:send) { |payload| sent << payload }

      described_class.run_all!

      expect(PayrollReminderLog.find_by!(pay_period: yesterday).reminder_type).to eq("overdue")
      expect(PayrollReminderLog.find_by!(pay_period: today).reminder_type).to eq("upcoming")
      expect(PayrollReminderLog.find_by!(pay_period: deadline).reminder_type).to eq("upcoming")
      expect(PayrollReminderLog.where(pay_period: after_deadline)).to be_empty
      expect(sent.map { |payload| payload[:html] }.join).to include("1 day past due", "Today", "in 3 days")
    end
  end

  describe ".run_all!" do
    around { |example| travel_to(Time.utc(2026, 6, 15, 12)) { example.run } }

    context "when no configs are enabled" do
      it "does nothing" do
        create(:payroll_reminder_config, company: company, enabled: false)
        expect(Resend::Emails).not_to receive(:send)
        described_class.run_all!
      end
    end

    context "with an enabled config and upcoming pay period" do
      let!(:config) do
        create(:payroll_reminder_config,
               company: company,
               enabled: true,
               recipients: [ "boss@test.com" ],
               days_before_due: 3,
               send_overdue_alerts: true)
      end

      let!(:pay_period) do
        create(:pay_period,
               company: company,
               start_date: PayrollBusinessClock.today - 14,
               end_date: PayrollBusinessClock.today,
               pay_date: PayrollBusinessClock.today + 2,
               status: "draft")
      end

      it "sends an upcoming reminder email" do
        expect(Resend::Emails).to receive(:send).with(
          hash_including(to: "boss@test.com", from: "payroll@test.com"),
          options: hash_including(idempotency_key: a_string_starting_with(described_class::IDEMPOTENCY_KEY_PREFIX))
        )
        described_class.run_all!

        log = PayrollReminderLog.where(reminder_type: "upcoming").last
        expect(log).to be_present
        expect(log.reminder_type).to eq("upcoming")
        expect(log.pay_period_id).to eq(pay_period.id)
        expect(log.delivered_recipients).to eq([ "boss@test.com" ])
      end

      it "does not send duplicate reminders" do
        expect(Resend::Emails).to receive(:send).once
        described_class.run_all!
        described_class.run_all!
      end

      it "does not send reminders for committed pay periods" do
        pay_period.update!(status: "committed")
        expect(Resend::Emails).not_to receive(:send)
        described_class.run_all!
      end
    end

    context "with an overdue pay period" do
      let!(:config) do
        create(:payroll_reminder_config,
               company: company,
               enabled: true,
               recipients: [ "boss@test.com" ],
               days_before_due: 3,
               send_overdue_alerts: true)
      end

      let!(:pay_period) do
        create(:pay_period,
               company: company,
               start_date: PayrollBusinessClock.today - 21,
               end_date: PayrollBusinessClock.today - 7,
               pay_date: PayrollBusinessClock.today - 3,
               status: "draft")
      end

      it "sends an overdue alert" do
        expect(Resend::Emails).to receive(:send).with(
          hash_including(to: "boss@test.com"),
          options: hash_including(idempotency_key: a_string_starting_with(described_class::IDEMPOTENCY_KEY_PREFIX))
        )
        described_class.run_all!

        log = PayrollReminderLog.where(reminder_type: "overdue").last
        expect(log.reminder_type).to eq("overdue")
      end

      it "skips overdue alerts when send_overdue_alerts is false" do
        config.update!(send_overdue_alerts: false)
        expect(Resend::Emails).not_to receive(:send)
        described_class.run_all!
      end
    end

    context "create_payroll reminder (no pay period exists yet)" do
      let!(:config) do
        create(:payroll_reminder_config,
               company: company,
               enabled: true,
               recipients: [ "boss@test.com" ],
               days_before_due: 3,
               send_overdue_alerts: false)
      end

      let!(:last_committed) do
        create(:pay_period,
               company: company,
               start_date: PayrollBusinessClock.today - 19,
               end_date: PayrollBusinessClock.today - 6,
               pay_date: PayrollBusinessClock.today - 1,
               status: "committed")
      end

      it "sends a create_payroll reminder when next period is missing and pay_date approaches" do
        # Biweekly: next period should be (end_date+1) to (end_date+14), pay_date offset = 5 days
        # Expected next: start = current-5, end = current+8, pay_date = current+13
        # With days_before_due=3, trigger = pay_date-3 = current+10, today < that, so no send yet
        # Let's adjust the last period so the next expected pay_date is within the window

        last_committed.update!(
          start_date: PayrollBusinessClock.today - 28,
          end_date: PayrollBusinessClock.today - 15,
          pay_date: PayrollBusinessClock.today - 10,
          status: "committed"
        )
        # Next expected: start=current-14, end=current-1, pay_date=current+4
        # Trigger = current+4 - 3 = current+1 → not yet
        # Adjust further so pay_date is within 3 days:
        last_committed.update!(
          start_date: PayrollBusinessClock.today - 25,
          end_date: PayrollBusinessClock.today - 12,
          pay_date: PayrollBusinessClock.today - 7,
          status: "committed"
        )
        # Next expected: start=current-11, end=current+2, pay_date=current+7
        # Trigger date: current+7-3 = current+4 → still future
        # Let's make it tight:
        last_committed.update!(
          start_date: PayrollBusinessClock.today - 30,
          end_date: PayrollBusinessClock.today - 17,
          pay_date: PayrollBusinessClock.today - 14,
          status: "committed"
        )
        # Next expected: start=current-16, end=current-3, pay_date=current
        # Trigger: current-3 → today >= that ✓
        # No existing period covers current-16..current-3 (only the committed one which ends at current-17)

        expect(Resend::Emails).to receive(:send).with(
          hash_including(to: "boss@test.com"),
          options: hash_including(idempotency_key: a_string_starting_with(described_class::IDEMPOTENCY_KEY_PREFIX))
        )

        described_class.run_all!

        log = PayrollReminderLog.where(reminder_type: "create_payroll").last
        expect(log).to be_present
        expect(log.pay_period_id).to be_nil
        expect(log.expected_pay_date).to eq(PayrollBusinessClock.today)
      end

      it "does not send create_payroll if the next period already exists" do
        last_committed.update!(
          start_date: PayrollBusinessClock.today - 30,
          end_date: PayrollBusinessClock.today - 17,
          pay_date: PayrollBusinessClock.today - 14,
          status: "committed"
        )

        # Create the expected next period (upcoming reminder may fire, but create_payroll should not)
        create(:pay_period,
               company: company,
               start_date: PayrollBusinessClock.today - 16,
               end_date: PayrollBusinessClock.today - 3,
               pay_date: PayrollBusinessClock.today,
               status: "draft")

        allow(Resend::Emails).to receive(:send)
        described_class.run_all!

        expect(PayrollReminderLog.where(reminder_type: "create_payroll")).to be_empty
      end

      it "does not send duplicate create_payroll reminders" do
        last_committed.update!(
          start_date: PayrollBusinessClock.today - 30,
          end_date: PayrollBusinessClock.today - 17,
          pay_date: PayrollBusinessClock.today - 14,
          status: "committed"
        )

        expect(Resend::Emails).to receive(:send).once
        described_class.run_all!
        described_class.run_all!
      end
    end

    context "when RESEND_API_KEY is missing" do
      before do
        allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return(nil)
      end

      it "skips all reminders" do
        create(:payroll_reminder_config, company: company, enabled: true, recipients: [ "boss@test.com" ])
        expect(Resend::Emails).not_to receive(:send)
        described_class.run_all!
      end
    end

    context "with an enabled test workspace config" do
      let!(:workspace) do
        create(
          :company,
          organization: company.organization,
          payroll_environment: "migration_rehearsal",
          test_workspace_purpose: "training_replay",
          migration_source_company: company,
          migration_rehearsal_status: "ready"
        )
      end

      before do
        create(:payroll_reminder_config, company: workspace, enabled: true, recipients: [ "boss@test.com" ])
        create(
          :pay_period,
          company: workspace,
          start_date: PayrollBusinessClock.today - 14,
          end_date: PayrollBusinessClock.today,
          pay_date: PayrollBusinessClock.today + 2,
          status: "draft"
        )
      end

      it "never sends production reminders" do
        expect(Resend::Emails).not_to receive(:send)

        described_class.run_all!

        expect(PayrollReminderLog.where(company: workspace)).to be_empty
      end
    end

    context "Resend idempotency keys and pre-send log checks" do
      let!(:config) do
        create(
          :payroll_reminder_config,
          company: company,
          enabled: true,
          recipients: [ "boss@test.com", "acct@test.com" ],
          days_before_due: 3,
          send_overdue_alerts: true
        )
      end

      let!(:pay_period) do
        create(
          :pay_period,
          company: company,
          start_date: PayrollBusinessClock.today - 14,
          end_date: PayrollBusinessClock.today,
          pay_date: PayrollBusinessClock.today + 2,
          status: "draft"
        )
      end

      it "sends the exact same idempotency key per recipient across re-runs after a database restore" do
        delivered = []
        allow(Resend::Emails).to receive(:send) do |payload, options: {}|
          delivered << [ payload.fetch(:to), options.fetch(:idempotency_key) ]
          { "id" => "em_rem" }
        end

        described_class.run_all!
        first_run = delivered.to_h
        expect(first_run.keys).to contain_exactly("boss@test.com", "acct@test.com")
        expect(first_run.values.uniq.size).to eq(2)
        expect(first_run.values).to all(start_with(described_class::IDEMPOTENCY_KEY_PREFIX))

        # Simulate a PITR restore rolling back payroll_reminder_logs and a
        # worker restart later (including after crossing midnight).
        PayrollReminderLog.delete_all
        delivered.clear

        travel 18.hours
        described_class.run_all!

        expect(delivered.to_h).to eq(first_run)
      end

      it "produces distinct keys for upcoming vs overdue reminders on the same pay period" do
        upcoming_key = described_class.idempotency_key(
          company_id: company.id,
          config_id: config.id,
          pay_period_id: pay_period.id,
          reminder_type: "upcoming",
          reminder_date: pay_period.pay_date,
          recipient: "boss@test.com"
        )
        overdue_key = described_class.idempotency_key(
          company_id: company.id,
          config_id: config.id,
          pay_period_id: pay_period.id,
          reminder_type: "overdue",
          reminder_date: pay_period.pay_date,
          recipient: "boss@test.com"
        )

        expect(upcoming_key).not_to eq(overdue_key)
      end

      it "keeps the create_payroll reminder key stable across re-runs" do
        pay_period.update!(
          start_date: PayrollBusinessClock.today - 30,
          end_date: PayrollBusinessClock.today - 17,
          pay_date: PayrollBusinessClock.today - 14,
          status: "committed"
        )
        config.update!(recipients: [ "boss@test.com" ])

        keys = []
        allow(Resend::Emails).to receive(:send) do |_payload, options: {}|
          keys << options.fetch(:idempotency_key)
          { "id" => "em_create" }
        end

        described_class.run_all!
        PayrollReminderLog.delete_all
        travel 5.hours
        described_class.run_all!

        expect(keys.size).to eq(2)
        expect(keys.first).to eq(keys.second)
      end

      it "checks payroll_reminder_logs before delivering even when send_period_reminder is called directly" do
        PayrollReminderLog.create!(
          company: company,
          pay_period: pay_period,
          reminder_type: "upcoming",
          recipients_snapshot: [ "boss@test.com" ],
          sent_at: Time.current
        )
        expect(StagingMailTransport).not_to receive(:deliver)
        expect(Rails.logger).not_to receive(:error)

        described_class.send(:send_period_reminder, config, pay_period, "upcoming")
      end
    end
  end

  describe ".calculate_next_period" do
    it "calculates biweekly correctly" do
      last = build(:pay_period, start_date: Date.new(2026, 3, 23), end_date: Date.new(2026, 4, 5), pay_date: Date.new(2026, 4, 10))
      result = described_class.send(:calculate_next_period, "biweekly", last)
      expect(result[:start_date]).to eq(Date.new(2026, 4, 6))
      expect(result[:end_date]).to eq(Date.new(2026, 4, 19))
      expect(result[:pay_date]).to eq(Date.new(2026, 4, 24))
    end

    it "calculates weekly correctly" do
      last = build(:pay_period, start_date: Date.new(2026, 3, 30), end_date: Date.new(2026, 4, 5), pay_date: Date.new(2026, 4, 7))
      result = described_class.send(:calculate_next_period, "weekly", last)
      expect(result[:start_date]).to eq(Date.new(2026, 4, 6))
      expect(result[:end_date]).to eq(Date.new(2026, 4, 12))
      expect(result[:pay_date]).to eq(Date.new(2026, 4, 14))
    end

    it "calculates semimonthly correctly (first half → second half)" do
      last = build(:pay_period, start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 15), pay_date: Date.new(2026, 4, 20))
      result = described_class.send(:calculate_next_period, "semimonthly", last)
      expect(result[:start_date]).to eq(Date.new(2026, 4, 16))
      expect(result[:end_date]).to eq(Date.new(2026, 4, 30))
      expect(result[:pay_date]).to eq(Date.new(2026, 5, 5))
    end

    it "calculates semimonthly correctly (second half → next month first half)" do
      last = build(:pay_period, start_date: Date.new(2026, 4, 16), end_date: Date.new(2026, 4, 30), pay_date: Date.new(2026, 5, 5))
      result = described_class.send(:calculate_next_period, "semimonthly", last)
      expect(result[:start_date]).to eq(Date.new(2026, 5, 1))
      expect(result[:end_date]).to eq(Date.new(2026, 5, 15))
      expect(result[:pay_date]).to eq(Date.new(2026, 5, 20))
    end

    it "calculates monthly correctly" do
      last = build(:pay_period, start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 31), pay_date: Date.new(2026, 4, 5))
      result = described_class.send(:calculate_next_period, "monthly", last)
      expect(result[:start_date]).to eq(Date.new(2026, 4, 1))
      expect(result[:end_date]).to eq(Date.new(2026, 4, 30))
      expect(result[:pay_date]).to eq(Date.new(2026, 5, 5))
    end
  end
end
