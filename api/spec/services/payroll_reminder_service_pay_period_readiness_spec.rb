# frozen_string_literal: true

require "rails_helper"
require "tmpdir"

# "Next pay period not ready" reminders: one email per period once a period
# that is not ready has its cutoff inside PayPeriodReadiness::Check::LEAD_TIME.
RSpec.describe PayrollReminderService do
  include_context "pay period readiness fixture"

  let!(:config) do
    create(:payroll_reminder_config, company: company, enabled: true, recipients: [ "payroll-team@example.com" ],
      days_before_due: 1, send_overdue_alerts: false)
  end
  let(:sent) { [] }
  # Firm staff logins, so these addresses get the full email (an address
  # with no login gets a plain copy).
  let!(:reminder_logins) do
    %w[payroll-team@example.com backup@example.com other@example.com].map do |email|
      create(:user, company: company, organization: org, role: "admin", email: email)
    end
  end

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

  # Round 5: one send attempt per recipient, never resent. The in-app
  # warning is the primary signal; the email is best effort.
  # M1.3 regression: what each transport answer records. A local production
  # copy's capture is "captured", never delivered; the other answers keep
  # their meaning.
  describe "transport answers" do
    def run_with(response)
      allow(StagingMailTransport).to receive(:deliver).and_return(response)
      run_at(guam.local(2026, 12, 3, 8))
      logs.sole
    end

    it "makes no decision-log call outside a local production copy" do
      %i[message upstream! record].each { |name| allow(LocalDeployment::MailEvents).to receive(name).and_call_original }
      run_with({ "id" => "re_123" })
      %i[message upstream! record].each { |name| expect(LocalDeployment::MailEvents).not_to have_received(name) }
    end

    it "records a provider acceptance as delivered" do
      expect(run_with({ "id" => "re_123" })).to have_attributes(delivered_recipients: [ "payroll-team@example.com" ])
    end

    it "records staging capture and suppression as not delivered" do
      expect(run_with({ "id" => "staging-captured", "staging_captured" => true })).to have_attributes(delivered_recipients: [],
        not_delivered_recipients: [ "payroll-team@example.com" ])
      PayrollReminderLog.delete_all
      expect(run_with(StagingMailTransport::SUPPRESSED.dup)).to have_attributes(not_delivered_recipients: [ "payroll-team@example.com" ])
    end

    it "records a local capture as captured: not delivered, not failed and never delivery unknown" do
      log = run_with({ "id" => "local-1", "local_captured" => true, "message_id" => "msg-1" })
      expect(log).to have_attributes(delivered_recipients: [], not_delivered_recipients: [], delivery_unknown_recipients: [])
      expect(log.delivery[PayrollReminderLog::LOCAL_CAPTURED]).to eq([ "payroll-team@example.com" ])
      travel_to(2.hours.from_now) { expect(log.reload.delivery_unknown_recipients).to eq([]) }
    end

    it "logs the configured recipients, the suppressed one and the capture as one message in a local production copy" do
      Dir.mktmpdir do |dir|
        # The fixture company is live; DemoOutbound treats it as a demo here.
        allow(DemoOutbound).to receive(:demo_target?).and_return(true)
        config.update!(recipients: [ "payroll-team@example.com", "unlisted@example.com" ])
        allow(ENV).to receive(:[]).with("DEPLOYMENT_ENV").and_return("local")
        allow(ENV).to receive(:[]).with("LOCAL_MAIL_CAPTURE_DIR").and_return(dir)
        allow(ENV).to receive(:fetch).with("LOCAL_MAIL_CAPTURE_DIR").and_return(dir)
        allow(ENV).to receive(:fetch).with(DemoOutbound::ENV_KEY, "").and_return("payroll-team@example.com")
        run_at(guam.local(2026, 12, 3, 8))

        events = File.readlines(File.join(dir, "events.jsonl")).map { |line| JSON.parse(line) }
        expect(events.map { |event| event["message_id"] }.uniq.size).to eq(1)
        expect(events.first).to include("event" => "message", "channel" => "payroll_reminder",
          "upstream_recipients" => [ "payroll-team@example.com", "unlisted@example.com" ])
        expect(events.drop(1).map { |event| event.slice("recipient", "outcome") }).to include(
          { "recipient" => "unlisted@example.com", "outcome" => "suppressed" },
          { "recipient" => "payroll-team@example.com", "outcome" => "captured" }
        )
        expect(logs.sole.delivery[PayrollReminderLog::LOCAL_CAPTURED]).to eq([ "payroll-team@example.com" ])
        expect(Resend::Emails).not_to have_received(:send)
      end
    end
  end

  describe "failed deliveries" do
    it "records a lost answer as delivery unknown and never resends it" do
      allow(Resend::Emails).to receive(:send) { raise Net::ReadTimeout }
      run_at(guam.local(2026, 12, 3, 8))
      expect(logs.sole).to have_attributes(delivered_recipients: [], delivery_unknown_recipients: [ "payroll-team@example.com" ])

      run_at(guam.local(2026, 12, 3, 9, 30))
      run_at(guam.local(2026, 12, 4, 8))
      run_at(guam.local(2026, 12, 8, 8))
      expect(Resend::Emails).to have_received(:send).once
    end

    it "records a refused send as not delivered and never resends it" do
      allow(Resend::Emails).to receive(:send) { raise Resend::Error, "The from address is not verified" }
      run_at(guam.local(2026, 12, 3, 8))
      expect(logs.sole).to have_attributes(not_delivered_recipients: [ "payroll-team@example.com" ], delivery_unknown_recipients: [])

      run_at(guam.local(2026, 12, 3, 9, 30))
      expect(Resend::Emails).to have_received(:send).once
    end

    it "keeps each recipient's single outcome after a partial failure" do
      config.update!(recipients: [ "payroll-team@example.com", "backup@example.com" ])
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        raise Net::ReadTimeout if payload[:to] == "backup@example.com"

        sent << payload.merge(options)
      end
      run_at(guam.local(2026, 12, 3, 8))
      run_at(guam.local(2026, 12, 3, 9, 30))

      expect(cutoff_emails.map { |email| email[:to] }).to eq([ "payroll-team@example.com" ])
      expect(logs.sole).to have_attributes(delivered_recipients: [ "payroll-team@example.com" ], delivery_unknown_recipients: [ "backup@example.com" ])
    end

    # Round 6 item 1: readiness and recipients are checked again before each send.
    it "skips later recipients once the period becomes ready mid-sweep" do
      run = second_half_run
      config.update!(recipients: [ "payroll-team@example.com", "backup@example.com" ])
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        sent << payload.merge(options)
        publish!(run, delivery: "delivered") if sent.size == 1
      end
      run_at(guam.local(2026, 12, 3, 8))

      expect(cutoff_emails.map { |email| email[:to] }).to eq([ "payroll-team@example.com" ])
      expect(logs.sole.skipped_recipients).to eq("not_needed" => [ "backup@example.com" ], "removed" => [], "no_access" => [])
    end

    it "skips a recipient removed from the settings mid-sweep" do
      config.update!(recipients: [ "payroll-team@example.com", "backup@example.com" ])
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        sent << payload.merge(options)
        config.update_columns(recipients: [ "payroll-team@example.com" ])
      end
      run_at(guam.local(2026, 12, 3, 8))

      expect(cutoff_emails.map { |email| email[:to] }).to eq([ "payroll-team@example.com" ])
      expect(logs.sole.skipped_recipients).to eq("not_needed" => [], "removed" => [ "backup@example.com" ], "no_access" => [])
    end

    # Round 7: reminders turned off mid-sweep stop the remaining sends.
    it "skips later recipients once reminders are turned off mid-sweep" do
      config.update!(recipients: [ "payroll-team@example.com", "backup@example.com" ])
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        sent << payload.merge(options)
        config.update_columns(enabled: false)
      end
      run_at(guam.local(2026, 12, 3, 8))

      expect(cutoff_emails.map { |email| email[:to] }).to eq([ "payroll-team@example.com" ])
      expect(logs.sole.skipped_recipients).to eq("not_needed" => [], "removed" => [ "backup@example.com" ], "no_access" => [])
    end

    # Round 7: each email is rendered from the period's alert at send time.
    it "renders each email from the period's current alert" do
      run = second_half_run
      config.update!(recipients: [ "payroll-team@example.com", "backup@example.com" ])
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        sent << payload.merge(options)
        publish!(run, delivery: "rejected") if sent.size == 1
      end
      run_at(guam.local(2026, 12, 3, 8))

      first, second = cutoff_emails
      expect(first[:html]).not_to include("didn't accept")
      expect(second[:html]).to include("didn't accept")
    end

    # Round 6 item 2: one address is sent once, whatever its case or spacing.
    it "sends once to an address listed twice" do
      config.update_columns(recipients: [ "payroll-team@example.com", "Payroll-Team@Example.com ", "PAYROLL-TEAM@example.com" ])
      run_at(guam.local(2026, 12, 3, 8))

      expect(cutoff_emails.map { |email| email[:to] }).to eq([ "payroll-team@example.com" ])
      expect(logs.sole.delivery["attempted"]).to eq([ "payroll-team@example.com" ])
    end

    # Round 6 non-blocking: an interrupted claim shows delivery unknown.
    it "shows an attempt with no recorded outcome as delivery unknown after an hour" do
      log = travel_to(guam.local(2026, 12, 3, 8)) do
        PayrollReminderLog.create!(company: company, reminder_type: "pay_period_not_ready", cycle_start_date: Date.new(2026, 11, 16),
          cycle_end_date: Date.new(2026, 11, 30), scheduled_pay_date: Date.new(2026, 12, 15), sent_at: Time.current,
          recipients_snapshot: { "attempted" => [ "payroll-team@example.com", "backup@example.com" ], "delivered" => [ "payroll-team@example.com" ] })
      end

      travel_to(guam.local(2026, 12, 3, 8, 30)) { expect(log.reload.delivery_unknown_recipients).to eq([]) }
      travel_to(guam.local(2026, 12, 3, 9, 30)) { expect(log.reload.delivery_unknown_recipients).to eq([ "backup@example.com" ]) }
    end

    it "skips a period that already has a claim, whatever its status" do
      travel_to(guam.local(2026, 12, 3, 8)) do
        PayrollReminderLog.create!(company: company, reminder_type: "pay_period_not_ready", cycle_start_date: Date.new(2026, 11, 16),
          cycle_end_date: Date.new(2026, 11, 30), scheduled_pay_date: Date.new(2026, 12, 15), sent_at: 2.days.ago,
          recipients_snapshot: { "attempted" => [ "payroll-team@example.com" ], "delivered" => [], "not_delivered" => [], "unknown" => [] })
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
