# frozen_string_literal: true

require "rails_helper"

# Every routine alert used to be titled "Portal update", so a client couldn't
# tell "we got your files" from "payroll is ready to approve", and staff
# couldn't see that files had arrived. The title now says what happened, and a
# pay period's alert opens that pay period.
RSpec.describe PortalNotifications::Email, "routine alert titles", :portal_notifications do
  let(:organization) { create(:organization, name: "Tasa Bookkeeping") }
  let(:company) { create(:company, organization: organization, name: "Harbor Finch Kitchen") }
  let(:period) do
    PayrollSubmissionPeriod.create!(company: company, start_date: Date.new(2026, 12, 14), end_date: Date.new(2026, 12, 27), source: "schedule")
  end

  around do |example|
    previous = ENV["FRONTEND_URL"]
    ENV["FRONTEND_URL"] = "https://payroll.example.test"
    example.run
  ensure
    ENV["FRONTEND_URL"] = previous
  end

  def event(type, subject: period, metadata: {})
    PortalNotificationEvent.new(company: company, event_type: type, subject: subject, metadata: metadata,
      category: PortalNotifications::EVENT_TYPES.fetch(type).fetch(:category), occurred_at: Time.current)
  end

  def email(audience, *events, mode: "immediate")
    described_class.new(audience: audience, delivery_mode: mode, events: events)
  end

  it "tells a client their files arrived, and opens that pay period" do
    mail = email("client", event("payroll_submission_acknowledged"))

    expect(mail.subject).to eq("Tasa Bookkeeping has your payroll files — Harbor Finch Kitchen (Dec 14 – Dec 27, 2026)")
    expect(mail.text).to include("Tasa Bookkeeping confirmed your payroll files for this pay period arrived.")
    expect(mail.link).to eq("https://payroll.example.test/companies/#{company.id}/payroll-files/#{period.id}")
  end

  it "reads as the later step when files were confirmed and used within one email" do
    mail = email("client", event("payroll_submission_acknowledged"), event("payroll_submission_imported"))

    expect(mail.subject).to start_with("Tasa Bookkeeping is working on your payroll — ")
    expect(mail.text).not_to include("new message or update")
  end

  it "tells staff that files arrived, or that they changed, and opens that pay period" do
    sent = email("staff", event("payroll_submission_sent", metadata: { "revision" => 1 }))
    updated = email("staff", event("payroll_submission_sent", metadata: { "revision" => 2 }))
    both = email("staff", event("payroll_submission_sent", metadata: { "revision" => 1 }), event("payroll_submission_sent", metadata: { "revision" => 2 }))

    expect(sent.subject).to eq("Payroll files sent — Harbor Finch Kitchen (Dec 14 – Dec 27, 2026)")
    expect(updated.subject).to start_with("Payroll files updated — ")
    expect(both.subject).to start_with("Payroll files sent — ")
    expect(sent.link).to eq("https://payroll.example.test/companies/#{company.id}/payroll-submissions/#{period.id}")
  end

  it "says who a message is from without quoting it" do
    thread = create(:client_portal_thread, company: company, subject: "Riley's private note")

    reply = email("client", event("staff_reply", subject: thread))
    expect(reply.subject).to eq("New message from Tasa Bookkeeping — Harbor Finch Kitchen")
    expect([ reply.text, reply.html ].join).not_to include("Riley")
    expect(email("staff", event("client_message", subject: thread)).subject).to eq("New message from your client — Harbor Finch Kitchen")
  end

  it "reads well when the firm has no name to show" do
    organization.name = " "

    expect(email("client", event("payroll_submission_acknowledged")).subject).to start_with("Your payroll firm has your payroll files")
    expect(email("client", event("staff_reply", subject: nil)).subject).to start_with("New message from your payroll firm")
  end

  it "keeps a general title for a digest and for a mix" do
    thread = create(:client_portal_thread, company: company)

    expect(email("client", event("payroll_submission_acknowledged"), mode: "digest").subject).to start_with("Daily portal digest — ")
    expect(email("client", event("staff_reply", subject: thread), event("employee_change_decided", subject: nil)).subject).to start_with("Portal update — ")
  end

  it "escapes a firm's own name and copes with a backslash or percent sign in it" do
    organization.update!(name: "T <b>&</b> 100% \\0 Co")

    mail = email("client", event("payroll_submission_acknowledged"))
    expect(mail.subject).to start_with("T <b>&</b> 100% \\0 Co has your payroll files")
    expect(mail.html).not_to include("<b>&</b>")
  end
end
