# frozen_string_literal: true

require "rails_helper"

# Round-0 testers got "You have a new message in the portal": not what was
# wanted, or by when. A file request email now says who asked (the firm, by
# its own name), that it is a file request, its due date or none, and links
# to that request. Never the title, which staff type and could be private.
RSpec.describe PortalNotifications::Email, :portal_notifications do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization, name: "Tasa <b>Bookkeeping</b> & Co") }
  let(:company) { create(:company, organization: organization, name: "Harbor Finch Kitchen") }
  let(:staff) { create(:user, company: company, organization: organization, role: "accountant") }
  let(:thread) { create(:client_portal_thread, company: company) }

  around do |example|
    previous = ENV["FRONTEND_URL"]
    ENV["FRONTEND_URL"] = "https://payroll.example.test"
    example.run
  ensure
    ENV["FRONTEND_URL"] = previous
  end

  def file_request!(title: "Riley's private medical note", due_on: Date.new(2026, 12, 30))
    PortalFileRequest.create!(company: company, client_portal_thread: thread, title: title, category: "payroll_source",
      requested_by: staff, status: "requested", due_on: due_on)
  end

  def event_for(request, event_type = "file_requested")
    PortalNotificationEvent.new(company: company, event_type: event_type, category: PortalNotifications::EVENT_TYPES.fetch(event_type).fetch(:category),
      metadata: { "file_request_id" => request.id, "thread_id" => request.client_portal_thread_id })
  end

  def email_for(*events)
    described_class.new(audience: "client", delivery_mode: "immediate", events: events)
  end

  it "says who asked, that it is a file request, and by when, and links to that request, never the title" do
    request = file_request!
    email = email_for(event_for(request))

    expect(email.subject).to eq("Tasa <b>Bookkeeping</b> & Co asked for a file — Harbor Finch Kitchen")
    expect(email.text).to include("Tasa <b>Bookkeeping</b> & Co sent you a file request in the portal. It's needed by Dec 30, 2026.")
    expect(email.link).to eq("https://payroll.example.test/companies/#{company.id}/messages?request=#{request.id}&thread_id=#{thread.id}")
    # The firm's own name is escaped in the HTML, never markup.
    expect(email.html).to include("Tasa &lt;b&gt;Bookkeeping&lt;/b&gt; &amp; Co asked for a file")
    expect(email.html).not_to include("<b>Bookkeeping</b>", "Cornerstone Payroll")
    [ email.subject, email.text, email.html ].each { |part| expect(part).not_to include("Riley", "medical") }
  end

  it "says when a request has no due date" do
    email = email_for(event_for(file_request!(due_on: nil)))

    expect(email.text).to include("It has no due date.")
    expect(email.text).not_to include("needed by")
  end

  it "sends one email per request" do
    first = event_for(file_request!(title: "Timesheet"))
    second = event_for(file_request!(title: "W-4"))

    expect(described_class.destination_group(first)).not_to eq(described_class.destination_group(second))
    expect(described_class.destination_group(first)).to eq(described_class.destination_group(event_for(PortalFileRequest.find(first.metadata["file_request_id"]))))
  end

  it "falls back to plain words without a firm name, and keeps other request steps as they were" do
    organization.update_column(:name, "")
    request = file_request!

    expect(email_for(event_for(request)).subject).to eq("Your payroll firm asked for a file — Harbor Finch Kitchen")
    reviewed = email_for(event_for(request, "file_request_reviewed"))
    expect(reviewed.subject).not_to include("asked for a file")
    expect(reviewed.link).to eq("https://payroll.example.test/companies/#{company.id}/messages")
  end

  describe "through the real alerts" do
    def client_user!(level = "manager")
      create(:user, company: company, organization: organization, role: "client", client_access_level: level).tap do |user|
        create(:company_assignment, user: user, company: company)
      end
    end

    def ask!(title)
      message = create(:client_portal_message, client_portal_thread: thread, company: company, author: staff, body: "Please send it")
      file_request!(title: title).tap { |request| PortalNotifications.file_request_step!("file_requested", request: request, message: message) }
    end

    def request_links
      captured_portal_emails.select { |email| email[:subject].include?("asked for a file") }.map { |email| [ email[:to], email[:text][/request=(\d+)/, 1].to_i ] }
    end

    it "emails every request in one unread conversation, even after an unread message" do
      manager = client_user!
      with_portal_email do
        PortalNotifications.message_created!(create(:client_portal_message, client_portal_thread: thread, company: company, author: staff, body: "Hello"))
        first = ask!("Timesheet")
        second = ask!("W-4")
        travel_to(3.minutes.from_now) { PortalNotifications::Dispatcher.run! }

        expect(request_links).to contain_exactly([ manager.email, first.id ], [ manager.email, second.id ])
      end
    end

    it "emails only this company's people who can send the file" do
      manager = client_user!
      client_user!("viewer")
      elsewhere = create(:company, organization: organization)
      create(:company_assignment, user: create(:user, company: elsewhere, organization: organization, role: "client"), company: elsewhere)
      with_portal_email do
        request = ask!("Timesheet")
        travel_to(3.minutes.from_now) { PortalNotifications::Dispatcher.run! }

        expect(request_links).to eq([ [ manager.email, request.id ] ])
      end
    end
  end
end
