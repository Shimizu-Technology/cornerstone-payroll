# frozen_string_literal: true

require "rails_helper"

# Firm tools retest (Dec 28): the approval reminder skipped exactly the state
# where the client had to approve, and the files reminder asked for files the
# client had already sent. Cycle: Nov 29 - Dec 12, 2026, paid Fri Dec 18.
# Files due Mon Dec 14, Approve by Wed Dec 16. With days_before_due 1 the
# files reminder opens Dec 13 and the approval reminder Dec 15, Guam time.
RSpec.describe PayrollReminderService do
  include ActiveSupport::Testing::TimeHelpers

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
    PayrollReminderLog.where(company: company, reminder_type: type).order(:id)
  end

  def sent_of(type)
    sent.select { |mail| mail[:subject].include?(type == "files_due" ? "files" : "approv") }
  end

  def run!(status: "approved")
    create(:pay_period, company: company, start_date: cycle_start, end_date: cycle_end, pay_date: Date.new(2026, 12, 18), status: status)
  end

  def package!(period, revision: 1, status: "pending", published: true, changes_requested: false, superseded: false, withdrawn: false)
    attributes = { company: company, pay_period: period, revision: revision, schema_version: "v1",
      calculation_checksum: SecureRandom.hex(32), generated_at: 1.day.ago, status: status, published_at: (published ? 1.day.ago : nil) }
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

  def submission_period!(status)
    PayrollSubmissionPeriod.create!(company: company, start_date: cycle_start, end_date: cycle_end, pay_date: Date.new(2026, 12, 18),
      source: "pay_period", status: status)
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
      expect(logs("approval_due").sole).to have_attributes(pay_period_id: period.id, cycle_start_date: cycle_start,
        cycle_end_date: cycle_end, scheduled_pay_date: Date.new(2026, 12, 18))

      # The job runs again that morning and the next day: still one email each.
      run_at(2026, 12, 15, 7)
      run_at(2026, 12, 16, 7)
      approvals = sent_of("approval_due")
      expect(approvals.map { |mail| mail[:to] }).to contain_exactly("Owner@Client.test", "staff@firm.test")

      client_mail = approvals.find { |mail| mail[:to] == "Owner@Client.test" }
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
      expect(logs("approval_due").sole.pay_period_id).to eq(period.id)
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

      client_mail = sent_of("files_due").find { |mail| mail[:to] == "Owner@Client.test" }
      expect(client_mail[:subject]).to eq("📁 Send payroll files by Dec 14 for Test Corp")
      expect(client_mail[:html]).to include("Send Harbor Light Bookkeeping the payroll files", "https://app.test.com/payroll-files/#{period.id}",
        "Send payroll files")
      staff_mail = sent_of("files_due").find { |mail| mail[:to] == "staff@firm.test" }
      expect(staff_mail[:subject]).to eq("📁 Payroll files due Dec 14 for Test Corp")
      expect(staff_mail[:html]).to include("hasn't sent its payroll files",
        "https://app.test.com/companies/#{company.id}/payroll-submissions/#{period.id}")
    end

    it "is sent when Cornerstone asked for a file again after the files came in" do
      period = submission_period!("received")
      request = file_request!(period, status: "requested")
      run_on(Date.new(2026, 12, 13))
      expect(logs("files_due").count).to eq(1)
      client_mail = sent_of("files_due").find { |mail| mail[:to] == "Owner@Client.test" }
      expect(client_mail[:html]).to include("still waiting on a file it asked you for: Signed timesheet", "Send the file you were asked for",
        "https://app.test.com/messages?thread_id=#{request.client_portal_thread_id}")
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

  describe "clients without firm tools" do
    let(:firm_ops) { false }

    it "still get no upcoming reminder for a payroll waiting on the client, as before" do
      package!(run!)
      run_on(Date.new(2026, 12, 16))
      expect(PayrollReminderLog.where(company: company)).to be_empty
      expect(sent).to be_empty
    end
  end
end
