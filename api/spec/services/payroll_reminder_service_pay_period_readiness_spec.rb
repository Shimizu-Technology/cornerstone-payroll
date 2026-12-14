# frozen_string_literal: true

require "rails_helper"

# "Next pay period not ready" reminders: one email per period once a period
# that is not ready has its cutoff inside PayPeriodReadiness::Check::LEAD_TIME.
RSpec.describe PayrollReminderService do
  include_context "pay period readiness fixture"

  let!(:config) do
    create(:payroll_reminder_config, company: company, enabled: true, recipients: [ "payroll-team@example.com" ],
      days_before_due: 1, send_overdue_alerts: false)
  end
  let(:sent) { [] }

  before do
    ensure_verified_test_tax_years(2026)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return("re_test_key")
    allow(ENV).to receive(:[]).with("RESEND_FROM_EMAIL").and_return("payroll@test.com")
    allow(ENV).to receive(:[]).with("MAILER_FROM_EMAIL").and_return(nil)
    allow(ENV).to receive(:fetch).with("FRONTEND_URL").and_return("https://app.test.com")
    allow(Resend::Emails).to receive(:send) { |payload, **options| sent << payload.merge(options) }
  end

  def run_at(time)
    travel_to(time) { described_class.run_all! }
  end

  def cutoff_emails
    sent.select { |email| email[:subject].start_with?("Next pay period") }
  end

  def logs
    PayrollReminderLog.where(company: company, reminder_type: "pay_period_not_ready").order(:id)
  end

  it "sends one reminder per period once the cutoff is inside the lead window" do
    run_at(guam.local(2026, 12, 1, 8))
    expect(cutoff_emails).to be_empty

    run_at(guam.local(2026, 12, 3, 8))
    email = cutoff_emails.sole
    expect(email[:subject]).to eq("Next pay period not ready for Coral Reef Cleaning: cutoff Dec 7 (estimated)")
    expect(email[:html]).to include("has no pay run yet", "publish its cutoff to AIRE time tracking", "December 7, 2026 at 5:00 PM Guam time",
      "https://app.test.com/companies/#{company.id}/pay-runs")
    expect(logs.sole).to have_attributes(
      company_id: company.id, pay_period_id: nil, expected_pay_date: nil, scheduled_pay_date: Date.new(2026, 12, 15),
      cycle_start_date: Date.new(2026, 11, 16), cycle_end_date: Date.new(2026, 11, 30)
    )
    expect(email.dig(:options, :idempotency_key)).to eq(described_class.idempotency_key(company_id: company.id, config_id: config.id,
      reminder_type: "pay_period_not_ready", reminder_date: "2026-11-16_2026-11-30", recipient: "payroll-team@example.com"))

    second_half_run
    run_at(guam.local(2026, 12, 4, 8))
    run_at(guam.local(2026, 12, 8, 8))
    expect(cutoff_emails.size).to eq(1)
  end

  # Review item 4: the claim used to follow the payday, not the period.
  it "sends once per period when its payday moves" do
    run_at(guam.local(2026, 12, 3, 8))
    second_half_run.update_columns(pay_date: Date.new(2026, 12, 16))
    run_at(guam.local(2026, 12, 4, 8))

    expect(cutoff_emails.size).to eq(1)
    expect(logs.sole.scheduled_pay_date).to eq(Date.new(2026, 12, 15))
  end

  it "sends one reminder to each period that shares a payday" do
    shared = { state: "needs_pay_run", source_kind: "calendar_source", source_name: "AIRE time tracking", pay_date: "2026-12-15",
      cutoff_at: cutoff.iso8601, pay_period_id: nil, company_id: company.id }
    allow_any_instance_of(PayPeriodReadiness::Check).to receive(:alerts).and_return([
      shared.merge(start_date: "2026-11-23", end_date: "2026-11-29"), shared.merge(start_date: "2026-11-30", end_date: "2026-12-06")
    ])
    run_at(guam.local(2026, 12, 3, 8))
    run_at(guam.local(2026, 12, 4, 8))

    expect(cutoff_emails.size).to eq(2)
    expect(logs.map { |log| [ log.cycle_start_date.iso8601, log.scheduled_pay_date.iso8601 ] })
      .to eq([ [ "2026-11-23", "2026-12-15" ], [ "2026-11-30", "2026-12-15" ] ])
  end

  # A failed or timed-out send is retried with the payload and idempotency key
  # of the first attempt, only while Resend keeps the key.
  describe "failed deliveries" do
    let(:attempts) { [] }

    def fail_first_send
      calls = 0
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        calls += 1
        attempts << payload.merge(options)
        raise Net::ReadTimeout if calls == 1

        sent << payload.merge(options)
      end
    end

    it "replays a timed-out reminder from the replay job with the same payload and key" do
      fail_first_send
      expect { run_at(guam.local(2026, 12, 3, 8)) }.to have_enqueued_job(PayrollReminderReplayJob).with(kind_of(Integer))
      expect(cutoff_emails).to be_empty
      expect(logs.sole).to have_attributes(delivered_recipients: [], pending_recipients: [ "payroll-team@example.com" ])

      travel_to(guam.local(2026, 12, 3, 9, 30)) { PayrollReminderReplayJob.perform_now(logs.sole.id) }
      expect(cutoff_emails.size).to eq(1)
      expect(attempts.map { |attempt| attempt.slice(:subject, :html, :options) }.uniq.size).to eq(1)
      expect(logs.sole).to have_attributes(delivered_recipients: [ "payroll-team@example.com" ], pending_recipients: [])

      run_at(guam.local(2026, 12, 4, 8))
      expect(cutoff_emails.size).to eq(1)
    end

    # Round 4 item 5: a retry after the cutoff used to render a new email.
    it "replays the frozen email even after the period's state changes" do
      fail_first_send
      run_at(guam.local(2026, 12, 7, 8))
      second_half_run
      run_at(guam.local(2026, 12, 8, 7, 30))

      expect(attempts.size).to eq(2)
      expect(attempts.last.slice(:subject, :html, :options)).to eq(attempts.first.slice(:subject, :html, :options))
      expect(cutoff_emails.sole[:subject]).to eq("Next pay period not ready for Coral Reef Cleaning: cutoff Dec 7 (estimated)")
    end

    it "marks an unanswered send delivery unknown after 24 hours instead of resending it" do
      allow(Resend::Emails).to receive(:send) { raise Net::ReadTimeout }
      run_at(guam.local(2026, 12, 3, 8))
      run_at(guam.local(2026, 12, 4, 8, 30))

      expect(Resend::Emails).to have_received(:send).once
      expect(logs.sole).to have_attributes(pending_recipients: [], delivery_unknown_recipients: [ "payroll-team@example.com" ])
      run_at(guam.local(2026, 12, 5, 8))
      expect(Resend::Emails).to have_received(:send).once
    end

    it "sends only to the recipients a partial failure missed" do
      config.update!(recipients: [ "payroll-team@example.com", "backup@example.com" ])
      fail_backup = true
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        raise Net::ReadTimeout if fail_backup && payload[:to] == "backup@example.com"

        sent << payload.merge(options)
      end
      run_at(guam.local(2026, 12, 3, 8))
      expect(cutoff_emails.map { |email| email[:to] }).to eq([ "payroll-team@example.com" ])
      expect(logs.sole).to have_attributes(delivered_recipients: [ "payroll-team@example.com" ], pending_recipients: [ "backup@example.com" ])

      fail_backup = false
      travel_to(guam.local(2026, 12, 3, 9, 30)) { PayrollReminderReplayJob.perform_now(logs.sole.id) }
      expect(cutoff_emails.map { |email| email[:to] }).to eq([ "payroll-team@example.com", "backup@example.com" ])
      expect(logs.sole.delivered_recipients).to contain_exactly("payroll-team@example.com", "backup@example.com")
    end

    it "leaves a claim another run is still sending alone" do
      travel_to(guam.local(2026, 12, 3, 8)) do
        PayrollReminderLog.create!(company: company, reminder_type: "pay_period_not_ready", cycle_start_date: Date.new(2026, 11, 16),
          cycle_end_date: Date.new(2026, 11, 30), scheduled_pay_date: Date.new(2026, 12, 15), sent_at: Time.current,
          recipients_snapshot: { "subject" => "s", "html" => "h", "reminder_date" => "2026-11-16_2026-11-30", "first_attempt_at" => Time.current.iso8601,
            "attempts" => 0, "delivered" => [], "pending" => [ "payroll-team@example.com" ], "unknown" => [] })
        described_class.run_all!
      end

      expect(cutoff_emails).to be_empty
    end
  end

  # Round 3 item 6: estimated dates and schedule blockers reach the email.
  it "labels estimated dates and carries a schedule blocker into the email" do
    company.pay_periods.find_by!(start_date: Date.new(2026, 11, 1)).update_columns(pay_date: Date.new(2026, 12, 4))
    run_at(guam.local(2026, 12, 3, 8))

    html = cutoff_emails.sole[:html]
    expect(html).to include("(estimated from the pay schedule)", "December 15, 2026 (from the pay schedule)",
      "Check the pay schedule:", "The previous regular payday must use the fixed scheduled date.")
  end

  # CodeRabbit: the log links the pay run when one exists.
  it "records the pay run on the reminder log when one exists" do
    run = second_half_run
    run_at(guam.local(2026, 12, 3, 8))

    expect(logs.sole.pay_period_id).to eq(run.id)
  end

  it "says the cutoff was missed and names the recovery steps when that is the first notice" do
    run = second_half_run
    run_at(guam.local(2026, 12, 8, 8))

    email = cutoff_emails.sole
    expect(email[:subject]).to eq("Next pay period missed its time cutoff for Coral Reef Cleaning")
    expect(email[:html]).to include("Lock without a published period", "Retrieve Finalized Batch",
      "https://app.test.com/companies/#{company.id}/pay-runs/#{run.id}")
  end

  it "tells staff when AIRE refused the published cutoff" do
    publish!(second_half_run, delivery: "rejected")
    run_at(guam.local(2026, 12, 3, 8))

    expect(cutoff_emails.sole[:html]).to include("didn't accept", "The pay date does not match AIRE&#39;s payroll calendar")
  end

  it "asks a native timekeeping client to create the pay period without promising enforcement" do
    native = demo_company_for(org, "native-reminder")
    enable_phone_clock!(native)
    schedule = confirmed_schedule(native, pay_date_rule: "semimonthly_15th_and_month_end",
      time_tracking_cutoff_rule: "after_previous_regular_payday", time_tracking_cutoff_days: 7)
    create(:pay_period, company: native, company_pay_schedule: schedule, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15),
      pay_date: Date.new(2026, 11, 30), status: "committed", committed_at: Time.current)
    create(:payroll_reminder_config, company: native, enabled: true, recipients: [ "payroll-team@example.com" ], days_before_due: 1)
    allow(DemoOutbound).to receive(:filter) { |emails:, **| emails }
    allow(DemoOutbound).to receive(:scoped) { |_company, &block| block.call }
    run_at(guam.local(2026, 12, 3, 8))

    html = cutoff_emails.find { |email| email[:subject].include?(native.name) }.fetch(:html)
    expect(html).to include("has no pay run yet", "Create it in Payroll.")
    expect(html).not_to match(/remind workers|apply the cutoff/)
  end

  it "sends nothing for a confirmed period or a client without time tracking" do
    publish!(second_half_run, delivery: "delivered")
    run_at(guam.local(2026, 12, 3, 8))
    expect(cutoff_emails).to be_empty

    other = create(:company, organization: org)
    create(:payroll_reminder_config, company: other, enabled: true, recipients: [ "other@example.com" ], days_before_due: 1)
    run_at(guam.local(2026, 12, 3, 8))
    expect(cutoff_emails).to be_empty
  end
end
