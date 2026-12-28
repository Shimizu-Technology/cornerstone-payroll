# frozen_string_literal: true

require "rails_helper"

# Firm tools retest (Dec 28): the approval reminder skipped exactly the state
# where the client had to approve, and the files reminder asked for files the
# client had already sent. Cycle: Nov 29 - Dec 12, 2026, paid Fri Dec 18.
# Files due Mon Dec 14, Approve by Wed Dec 16. With days_before_due 1 the
# files reminder opens Dec 13 and the approval reminder Dec 15, Guam time.
RSpec.describe PayrollReminderService do
  include ActiveSupport::Testing::TimeHelpers
  include UnreadablePayLineFixture

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:org) { create(:organization, name: "Harbor Light Bookkeeping") }
  let(:company) { create(:company, organization: org, name: "Test Corp", pay_frequency: "biweekly", client_payroll_approval_required: true) }
  let(:staff) { create(:user, company: company, organization: org, role: "org_admin", email: "staff@firm.test") }
  let!(:client) { create(:user, :with_client_assignment, company: company, organization: org, role: "client", email: "owner@client.test") }
  let!(:config) do
    create(:payroll_reminder_config, company: company, enabled: true, recipients: [ "Owner@Client.test", staff.email ],
      days_before_due: 1, send_overdue_alerts: false)
  end
  let(:cycle_start) { Date.new(2026, 11, 29) }
  let(:cycle_end) { Date.new(2026, 12, 12) }
  let(:sent) { [] }
  let(:firm_ops) { true }

  before do
    ensure_verified_test_tax_years(2026)
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28),
      pay_date: Date.new(2026, 12, 4), status: "committed")
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: staff) if firm_ops
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:[]).with("RESEND_API_KEY").and_return("re_test_key")
    allow(ENV).to receive(:[]).with("RESEND_FROM_EMAIL").and_return("payroll@test.com")
    allow(ENV).to receive(:[]).with("MAILER_FROM_EMAIL").and_return(nil)
    allow(ENV).to receive(:fetch).with("FRONTEND_URL").and_return("https://app.test.com")
    allow(Resend::Emails).to receive(:send) { |payload, **options| sent << payload.merge(options) }
  end

  def run_at(*time)
    travel_to(guam.local(*time)) { described_class.run_all! }
  end

  def run_on(date)
    run_at(date.year, date.month, date.day, 7)
  end

  def logs(type)
    PayrollReminderLog.where(company: company, reminder_type: type == "approval_due" ? described_class::APPROVAL_TYPE : type).order(:id)
  end

  def sent_to
    sent.map { |mail| mail[:to] }
  end

  def sent_of(type)
    sent.select { |mail| mail[:subject].include?(type == "files_due" ? "files" : "approv") }
  end

  def run!(status: "approved", **attributes)
    create(:pay_period, company: company, start_date: cycle_start, end_date: cycle_end, pay_date: Date.new(2026, 12, 18), status: status, **attributes)
  end

  # The payroll as it stands, unless checksum says it changed since sharing.
  def package!(period, revision: 1, status: "pending", published: true, changes_requested: false, superseded: false, withdrawn: false,
    checksum: PayrollReview::CalculationSnapshot.new(pay_period: period).call.fetch(:checksum))
    attributes = { company: company, pay_period: period, revision: revision, schema_version: "v1",
      calculation_checksum: checksum, generated_at: 1.day.ago, status: status, published_at: (published ? 1.day.ago : nil) }
    attributes[:sent_for_client_approval_at] = 1.day.ago if published
    if changes_requested
      attributes.merge!(changes_requested_at: 2.hours.ago, changes_requested_by: client, change_request_note: "Add an hour for Kai")
    end
    if withdrawn
      attributes.merge!(change_request_withdrawn_at: 1.hour.ago, change_request_withdrawn_by: client)
    end
    if status == "approved"
      attributes.merge!(approved_at: 1.hour.ago, approved_by: client, approval_recorded_by: client,
        approval_method: "client_portal", approval_acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT)
    end
    attributes.merge!(status: "superseded", superseded_at: 30.minutes.ago, supersession_reason: "Staff unapproved payroll.") if superseded
    PayrollReviewPackage.create!(attributes)
  end

  def submission_period!(status, **attributes)
    PayrollSubmissionPeriod.create!(company: company, start_date: cycle_start, end_date: cycle_end, pay_date: Date.new(2026, 12, 18),
      source: "pay_period", status: status, **attributes)
  end

  # Staff take the payroll back and share it again, unchanged.
  def share_again!(period)
    period.payroll_review_packages.current.each do |package|
      package.update!(status: "superseded", superseded_at: Time.current, supersession_reason: "Staff unapproved payroll.")
    end
    package!(period, revision: period.payroll_review_packages.maximum(:revision).to_i + 1)
  end

  def client_login!(email, access_level: "manager", **attributes)
    create(:user, :with_client_assignment, company: company, organization: org, role: "client", email: email,
      client_access_level: access_level, **attributes)
  end

  def file_request!(period, status:)
    thread = ClientPortalThread.create!(company: company, subject: "Payroll files", created_by: staff)
    PortalFileRequest.create!(company: company, client_portal_thread: thread, payroll_submission_period: period,
      title: "Signed timesheet", category: ClientDocument::CATEGORIES.first, status: status, requested_by: staff)
  end

  describe "approval reminder" do
    it "goes out when staff approved and the payroll waits on the client, from Guam midnight, once per person" do
      period = run!
      package!(period)

      # Dec 14 23:59 ChST: the window opens Dec 15 in Guam, still Dec 14 in UTC either side of midnight.
      run_at(2026, 12, 14, 23, 59)
      expect(logs("approval_due")).to be_empty

      run_at(2026, 12, 15, 0, 1)
      expect(logs("approval_due").sole).to have_attributes(reminded_pay_period_id: period.id, cycle_start_date: cycle_start,
        cycle_end_date: cycle_end, scheduled_pay_date: Date.new(2026, 12, 18))

      # The job runs again that morning and the next day: still one email each.
      run_at(2026, 12, 15, 7)
      run_at(2026, 12, 16, 7)
      approvals = sent_of("approval_due")
      expect(approvals.map { |mail| mail[:to] }).to contain_exactly("owner@client.test", "staff@firm.test")
      expect(logs("approval_due").sole.delivered_recipients).to contain_exactly("owner@client.test", "staff@firm.test")

      client_mail = approvals.find { |mail| mail[:to] == "owner@client.test" }
      expect(client_mail[:subject]).to eq("✅ Please approve payroll by Dec 16 for Test Corp")
      expect(client_mail[:html]).to include("Harbor Light Bookkeeping sent the payroll for", "approve it or ask for a change by",
        "December 16, 2026", "https://app.test.com/companies/#{company.id}/pay-runs/#{period.id}", "Review and approve payroll",
        "Harbor Light Bookkeeping's working deadlines")
      expect(client_mail[:html]).not_to include("Cornerstone's working deadlines")

      staff_mail = approvals.find { |mail| mail[:to] == "staff@firm.test" }
      expect(staff_mail[:subject]).to eq("✅ Payroll approval due Dec 16 for Test Corp")
      expect(staff_mail[:html]).to include("is waiting on the client's approval", "Waiting on the client&#39;s approval", "Follow up with the client",
        "https://app.test.com/companies/#{company.id}/pay-runs/#{period.id}", "Open the pay run")
      expect(approvals.map { |mail| mail.dig(:options, :idempotency_key) }.uniq.size).to eq(2)
    end

    it "is not sent after Guam midnight ends the Approve by day" do
      package!(run!)
      run_at(2026, 12, 17, 0, 1)
      expect(logs("approval_due")).to be_empty
    end

    it "is sent at the last minute of the Approve by day in Guam" do
      package!(run!)
      run_at(2026, 12, 16, 23, 59)
      expect(logs("approval_due").count).to eq(1)
    end

    it "is not sent once the client approved" do
      package!(run!, status: "approved")
      run_on(Date.new(2026, 12, 15))
      expect(logs("approval_due")).to be_empty
    end

    it "stops reaching people once the client approves while it goes out" do
      package = package!(run!)
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        sent << payload.merge(options)
        package.update!(status: "approved", approved_at: Time.current, approved_by: client, approval_recorded_by: client,
          approval_method: "client_portal", approval_acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT)
      end
      run_on(Date.new(2026, 12, 15))
      expect(sent_to.size).to eq(1)
      expect(logs("approval_due").sole.delivery["skipped_not_needed"].size).to eq(1)
    end

    it "is not sent while the client's change request is open" do
      package!(run!, changes_requested: true)
      run_on(Date.new(2026, 12, 15))
      expect(logs("approval_due")).to be_empty
    end

    it "is not sent when staff took the payroll back (unapproved), and goes out once it is sent again" do
      period = run!(status: "calculated")
      package!(period, changes_requested: true, superseded: true)
      run_on(Date.new(2026, 12, 15))
      expect(logs("approval_due")).to be_empty

      # Change made, recalculated, approved and shared again as revision 2.
      period.update!(status: "approved")
      package!(period, revision: 2)
      run_at(2026, 12, 15, 15)
      expect(logs("approval_due").sole.reminded_pay_period_id).to eq(period.id)
      expect(sent_of("approval_due").size).to eq(2)
    end

    it "goes out again after the client took back their own change request" do
      period = run!
      package!(period, changes_requested: true, withdrawn: true, superseded: true)
      package!(period, revision: 2)
      run_on(Date.new(2026, 12, 15))
      expect(logs("approval_due").count).to eq(1)
    end

    it "is not sent before staff send the payroll, or for a committed payroll" do
      run!(status: "calculated")
      run_on(Date.new(2026, 12, 15))
      expect(logs("approval_due")).to be_empty

      PayPeriod.find_by!(company: company, start_date: cycle_start).update!(status: "committed")
      run_on(Date.new(2026, 12, 16))
      expect(logs("approval_due")).to be_empty
    end

    it "gives each of two runs with the same dates its own reminder and link" do
      first = run!
      second = run!(run_purpose: "final")
      package!(first)
      package!(second)

      run_on(Date.new(2026, 12, 15))
      expect(logs("approval_due").map(&:reminded_pay_period_id)).to contain_exactly(first.id, second.id)
      links = sent_of("approval_due").select { |mail| mail[:to] == "owner@client.test" }.map { |mail| mail[:html][%r{/pay-runs/\d+}] }
      expect(links).to contain_exactly("/pay-runs/#{first.id}", "/pay-runs/#{second.id}")
    end

    it "is not sent, and every page says staff must act, when the payroll changed after it was shared" do
      period = run!
      package = package!(period, checksum: "0" * 64)

      expect(PayrollReview::ClientDecisionStage.call(period, package)).to eq(%w[awaiting_approval cornerstone])
      expect(PayrollReview::ClientDecisionStage.staff_step(period, package)).to eq(:payroll_changed)
      run_on(Date.new(2026, 12, 15))
      expect(logs("approval_due")).to be_empty
      expect(ClientDashboardSummary.new(company: company, user: client).send(:pending_approvals)).to be_empty
    end

    it "is not sent when employee time changed after staff approved" do
      period = run!
      package = package!(period)
      allow_any_instance_of(PayrollSourceFreshness).to receive(:client_approval_problem)
        .and_return(PayrollSourceFreshness::StaleError.new("payroll_source_changed", "Time changed after Cornerstone approval."))

      expect(PayrollReview::ClientDecisionStage.staff_step(period, package)).to eq(:time_changed)
      expect(PayrollReview::ClientDecisionStage.call(period, package)).to eq(%w[awaiting_approval cornerstone])
      run_on(Date.new(2026, 12, 15))
      expect(logs("approval_due")).to be_empty
    end

    it "sends a new Approve by date after the payroll is shared again, and never the same date twice" do
      period = run!
      package!(period)
      run_on(Date.new(2026, 12, 15))
      expect(sent_of("approval_due").size).to eq(2)

      # Shared again with the same date: nothing more.
      share_again!(period)
      run_at(2026, 12, 15, 15)
      expect(sent_of("approval_due").size).to eq(2)

      # Shared again with a later Approve by date: that date gets its own.
      submission_period!("received", approval_due_on: Date.new(2026, 12, 17))
      share_again!(period)
      run_on(Date.new(2026, 12, 16))
      run_on(Date.new(2026, 12, 17))
      expect(logs("approval_due").map { |log| log.delivery["due_on"] }).to eq(%w[2026-12-16 2026-12-17])
      expect(sent_of("approval_due").size).to eq(4)
    end

    it "counts an Approve by email sent before this change for the same dates" do
      period = run!
      package!(period)
      PayrollReminderLog.create!(company: company, pay_period: period, reminder_type: "approval_due", cycle_start_date: cycle_start,
        cycle_end_date: cycle_end, scheduled_pay_date: Date.new(2026, 12, 18), recipients_snapshot: [ "owner@client.test" ], sent_at: 2.days.ago)
      run_on(Date.new(2026, 12, 15))
      expect(sent).to be_empty
    end

    it "goes once per pay run and date, even when the run's dates change in between" do
      period = run!
      package!(period)
      run_on(Date.new(2026, 12, 15))
      expect(sent_of("approval_due").size).to eq(2)

      # Staff move the run's start date and share it again; the Approve by date stays Dec 16.
      period.update_columns(start_date: cycle_start + 1.day)
      share_again!(period.reload)
      expect(PayrollReview::ClientDecisionStage.waiting_on_client?(period)).to be(true)
      run_at(2026, 12, 15, 15)
      run_on(Date.new(2026, 12, 16))
      expect(sent_of("approval_due").size).to eq(2)
      expect(logs("approval_due").count).to eq(1)
    end

    it "is not sent, and every page says staff must act, when a pay line's details can't be shown to the client" do
      period = run!
      unreadable_pay_line!(period)
      package = package!(period)

      expect(PayrollReview::ClientDecisionStage.staff_step(period, package)).to eq(:details_unavailable)
      expect(PayrollReview::ClientDecisionStage.call(period, package)).to eq(%w[awaiting_approval cornerstone])
      run_on(Date.new(2026, 12, 15))
      expect(logs("approval_due")).to be_empty
      expect(ClientDashboardSummary.new(company: company, user: client).send(:pending_approvals)).to be_empty
    end

    it "is not sent when the client doesn't approve payroll" do
      company.update!(client_payroll_approval_required: false)
      run!
      run_on(Date.new(2026, 12, 15))
      expect(logs("approval_due")).to be_empty
    end
  end

  describe "files reminder" do
    it "is not sent when the client already sent the files for the cycle" do
      submission_period!("received")
      run!(status: "calculated")
      run_at(2026, 12, 13, 0, 1)
      expect(logs("files_due")).to be_empty
    end

    it "is sent while the files are still needed, to each person in their own words" do
      period = submission_period!("waiting_for_files")
      company.update!(payroll_intake_source_types: %w[cornerstone_workbook], payroll_intake_primary_portal_source: "cornerstone_workbook")

      # Dec 12 23:59 ChST: not yet. Dec 13 00:01 ChST (still Dec 12 in UTC): sent.
      run_at(2026, 12, 12, 23, 59)
      expect(logs("files_due")).to be_empty
      run_at(2026, 12, 13, 0, 1)
      run_at(2026, 12, 14, 7)
      expect(logs("files_due").count).to eq(1)

      client_mail = sent_of("files_due").find { |mail| mail[:to] == "owner@client.test" }
      expect(client_mail[:subject]).to eq("📁 Send payroll files by Dec 14 for Test Corp")
      expect(client_mail[:html]).to include("Send Harbor Light Bookkeeping the payroll files",
        "https://app.test.com/companies/#{company.id}/payroll-files/#{period.id}", "Send payroll files")
      staff_mail = sent_of("files_due").find { |mail| mail[:to] == "staff@firm.test" }
      expect(staff_mail[:subject]).to eq("📁 Payroll files due Dec 14 for Test Corp")
      expect(staff_mail[:html]).to include("hasn't sent its payroll files",
        "https://app.test.com/companies/#{company.id}/payroll-submissions/#{period.id}")
    end

    it "stops reaching people once the files arrive while it goes out" do
      period = submission_period!("waiting_for_files")
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        sent << payload.merge(options)
        period.update!(status: "received")
      end
      run_on(Date.new(2026, 12, 13))
      expect(sent_to.size).to eq(1)
      expect(logs("files_due").sole.delivery["skipped_not_needed"].size).to eq(1)
    end

    it "keeps reaching people when a new run for the same dates still needs a file" do
      period = submission_period!("received")
      file_request!(period, status: "requested")
      first = run!
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        sent << payload.merge(options)
        first.update_column(:status, "committed")
        run!(status: "draft", run_purpose: "bonus") if company.pay_periods.where(status: "draft").none?
      end
      run_on(Date.new(2026, 12, 13))
      expect(sent_to.size).to eq(2)
    end

    it "stops reaching people once a run is created and approved while it goes out" do
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        sent << payload.merge(options)
        run!
      end
      run_on(Date.new(2026, 12, 13))
      expect(sent_to.size).to eq(1)
    end

    it "is sent when Cornerstone asked for a file again after the files came in" do
      period = submission_period!("received")
      request = file_request!(period, status: "requested")
      run_on(Date.new(2026, 12, 13))
      expect(logs("files_due").count).to eq(1)
      client_mail = sent_of("files_due").find { |mail| mail[:to] == "owner@client.test" }
      expect(client_mail[:html]).to include("still waiting on a file it asked you for: Signed timesheet", "Send the file you were asked for",
        "https://app.test.com/companies/#{company.id}/messages?request=#{request.id}&amp;thread_id=#{request.client_portal_thread_id}")
    end

    it "is sent for a file asked for even when the payroll is already approved" do
      period = submission_period!("received")
      request = file_request!(period, status: "requested")
      package!(run!)
      run_on(Date.new(2026, 12, 13))
      expect(logs("files_due").count).to eq(1)
      expect(sent_of("files_due").find { |mail| mail[:to] == "owner@client.test" }[:html]).to include("Signed timesheet", "request=#{request.id}")
    end

    it "is not sent for an approved payroll whose files came some other way" do
      package!(run!)
      run_on(Date.new(2026, 12, 13))
      expect(logs("files_due")).to be_empty
    end

    it "links to the page where files are sent when the period isn't saved yet" do
      company.update!(payroll_intake_source_types: %w[cornerstone_workbook], payroll_intake_primary_portal_source: "cornerstone_workbook")
      run_on(Date.new(2026, 12, 13))
      client_mail = sent_of("files_due").find { |mail| mail[:to] == "owner@client.test" }
      staff_mail = sent_of("files_due").find { |mail| mail[:to] == "staff@firm.test" }
      expect(client_mail[:html]).to include(%(href="https://app.test.com/companies/#{company.id}/payroll-files"))
      expect(staff_mail[:html]).to include(%(href="https://app.test.com/companies/#{company.id}/payroll-submissions"))
    end

    it "counts a file the client sent back in answer as in" do
      period = submission_period!("received")
      file_request!(period, status: "responded")
      run_on(Date.new(2026, 12, 13))
      expect(logs("files_due")).to be_empty
    end

    it "is still sent when nothing was sent for the cycle" do
      run_on(Date.new(2026, 12, 13))
      expect(logs("files_due").count).to eq(1)
    end
  end

  describe "who gets what" do
    it "sends nothing to a login that is off, whose access expired, or that can't open this company" do
      client_login!("off@client.test", active: false)
      expired = create(:user, company: company, organization: org, role: "client", email: "expired@client.test")
      CompanyAssignment.create!(user: expired, company: company).update_column(:expires_at, guam.local(2026, 12, 1))
      other = create(:company, organization: org, name: "Other Co")
      create(:user, :with_client_assignment, company: other, organization: org, role: "client", email: "elsewhere@client.test")
      config.update!(recipients: [ "owner@client.test", "off@client.test", "expired@client.test", "elsewhere@client.test" ])
      package!(run!)

      run_on(Date.new(2026, 12, 15))
      expect(sent_to).to eq([ "owner@client.test" ])
    end

    it "sends an address with no login a plain copy, without names, amounts or request titles" do
      config.update!(recipients: [ "owner@client.test", "bookkeeper@outside.test" ])
      period = submission_period!("received")
      file_request!(period, status: "requested")
      run_on(Date.new(2026, 12, 13))

      plain = sent.find { |mail| mail[:to] == "bookkeeper@outside.test" }
      expect(plain[:subject]).to eq("Payroll reminder: files due Dec 14")
      expect(plain[:html]).to include("Payroll files due", "No login uses this email address", "December 14, 2026", "December 18, 2026")
      expect(plain[:html]).not_to include("Test Corp", "Harbor Light", "Signed timesheet", "href=\"https://app.test.com")
      expect(sent.find { |mail| mail[:to] == "owner@client.test" }[:html]).to include("Signed timesheet")
    end

    it "sends view-only logins nothing, since they can't send files or approve" do
      client_login!("viewer@client.test", access_level: "viewer")
      config.update!(recipients: [ "owner@client.test", "viewer@client.test" ])
      package!(run!)
      run_on(Date.new(2026, 12, 13))
      run_on(Date.new(2026, 12, 15))
      expect(sent_to).not_to include("viewer@client.test")
      expect(sent_to).to include("owner@client.test")
    end

    it "sends one email to a mailbox listed twice, matching Gmail aliases to their login" do
      client_login!("kai.owner@gmail.com")
      config.update!(recipients: [ "kaiowner@gmail.com", "Kai.Owner+payroll@gmail.com", staff.email ])
      package!(run!)
      run_on(Date.new(2026, 12, 15))
      expect(sent_to).to eq([ "kaiowner@gmail.com", "staff@firm.test" ])
      expect(sent.first[:subject]).to eq("✅ Please approve payroll by Dec 16 for Test Corp")
    end

    it "after a restart, reaches only the people not tried yet, and never resends one that may have gone out" do
      config.update!(recipients: [ "owner@client.test", staff.email, "third@outside.test" ])
      package!(run!)
      calls = 0
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        calls += 1
        raise Interrupt if calls == 2 # the worker stops while the second email is going out

        sent << payload.merge(options)
      end
      expect { run_on(Date.new(2026, 12, 15)) }.to raise_error(Interrupt)
      log = logs("approval_due").sole
      expect(log.delivery["attempted"]).to eq([ "owner@client.test", "staff@firm.test" ])

      allow(Resend::Emails).to receive(:send) { |payload, **options| sent << payload.merge(options) }
      run_at(2026, 12, 15, 9)
      run_at(2026, 12, 16, 7)
      expect(sent_to).to eq([ "owner@client.test", "third@outside.test" ])
      expect(log.reload.delivered_recipients).to eq([ "owner@client.test", "third@outside.test" ])
      expect(log.delivery_unknown_recipients).to eq([ "staff@firm.test" ])
    end
  end

  describe "clients without firm tools" do
    let(:firm_ops) { false }

    it "send the upcoming reminder only to people who may see it, and a plain copy to an address with no login" do
      client_login!("off@client.test", active: false)
      config.update!(recipients: [ "Owner@Client.test", staff.email, "off@client.test", "bookkeeper@outside.test" ])
      run!(status: "calculated")
      run_on(Date.new(2026, 12, 17))

      expect(PayrollReminderLog.where(company: company, reminder_type: "upcoming").sole.delivered_recipients)
        .to eq([ "owner@client.test", "staff@firm.test", "bookkeeper@outside.test" ])
      expect(sent_to).to contain_exactly("owner@client.test", "staff@firm.test", "bookkeeper@outside.test")
      expect(sent.find { |mail| mail[:to] == "staff@firm.test" }[:subject]).to start_with("📋 Reminder: Payroll due for Test Corp")
      plain = sent.find { |mail| mail[:to] == "bookkeeper@outside.test" }
      expect(plain[:subject]).to eq("Payroll reminder: pay date Dec 18")
      expect(plain[:html]).not_to include("Test Corp")
    end

    {
      "upcoming" => [ Date.new(2026, 12, 17), "calculated" ],
      "overdue" => [ Date.new(2026, 12, 19), "calculated" ],
      "create_payroll" => [ Date.new(2026, 12, 17), nil ]
    }.each do |type, (day, status)|
      it "keeps sending the #{type} reminder to everyone else when one send fails, and never sends it twice" do
        config.update!(recipients: [ "owner@client.test", staff.email, "bookkeeper@outside.test" ], send_overdue_alerts: true)
        run!(status: status) if status
        allow(Resend::Emails).to receive(:send) do |payload, **options|
          raise Resend::Error, "mailbox refused" if payload[:to] == "owner@client.test"

          sent << payload.merge(options)
        end
        run_on(day)
        run_at(day.year, day.month, day.day, 15)

        log = PayrollReminderLog.where(company: company, reminder_type: type).sole
        expect(sent_to).to eq([ "staff@firm.test", "bookkeeper@outside.test" ])
        expect(log.delivered_recipients).to eq([ "staff@firm.test", "bookkeeper@outside.test" ])
        expect(log.not_delivered_recipients).to eq([ "owner@client.test" ])
      end
    end

    it "after a restart, reaches only the people not tried yet, and never resends one that may have gone out" do
      config.update!(recipients: [ "owner@client.test", staff.email, "bookkeeper@outside.test" ])
      run!(status: "calculated")
      calls = 0
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        calls += 1
        raise Interrupt if calls == 2

        sent << payload.merge(options)
      end
      expect { run_on(Date.new(2026, 12, 17)) }.to raise_error(Interrupt)

      allow(Resend::Emails).to receive(:send) { |payload, **options| sent << payload.merge(options) }
      run_at(2026, 12, 17, 15)
      expect(sent_to).to eq([ "owner@client.test", "bookkeeper@outside.test" ])
      expect(PayrollReminderLog.where(company: company, reminder_type: "upcoming").sole.delivery["attempted"])
        .to eq([ "owner@client.test", "staff@firm.test", "bookkeeper@outside.test" ])
    end

    it "reads each person's access again right before their send" do
      config.update!(recipients: [ "owner@client.test", staff.email ])
      run!(status: "calculated")
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        staff.update!(active: false) # turned off while the first email goes out
        sent << payload.merge(options)
      end
      run_on(Date.new(2026, 12, 17))

      expect(sent_to).to eq([ "owner@client.test" ])
      expect(PayrollReminderLog.where(company: company, reminder_type: "upcoming").sole.skipped_recipients["no_access"]).to eq([ "staff@firm.test" ])
    end

    it "sends one email to a mailbox listed twice" do
      client_login!("kai.owner@gmail.com")
      config.update!(recipients: [ "kaiowner@gmail.com", "Kai.Owner+payroll@gmail.com" ])
      run!(status: "calculated")
      run_on(Date.new(2026, 12, 17))
      expect(sent_to).to eq([ "kaiowner@gmail.com" ])
    end

    it "sends nothing, and keeps nothing, when nobody on the list may be emailed" do
      client_login!("off@client.test", active: false)
      config.update!(recipients: [ "off@client.test" ])
      run!(status: "calculated")
      run_on(Date.new(2026, 12, 17))
      expect(sent).to be_empty
      expect(PayrollReminderLog.where(company: company)).to be_empty
    end

    it "counts an upcoming reminder sent before per-person sends as finished" do
      period = run!(status: "calculated")
      PayrollReminderLog.create!(company: company, pay_period: period, reminder_type: "upcoming", recipients_snapshot: [ "owner@client.test" ],
        sent_at: 1.day.ago)
      run_on(Date.new(2026, 12, 17))
      expect(sent).to be_empty
    end

    it "still get no upcoming reminder for a payroll waiting on the client, as before" do
      package!(run!)
      run_on(Date.new(2026, 12, 16))
      expect(PayrollReminderLog.where(company: company)).to be_empty
      expect(sent).to be_empty
    end
  end
end
