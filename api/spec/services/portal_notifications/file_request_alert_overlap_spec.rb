# frozen_string_literal: true

require "rails_helper"

# Two questions from #1587's review, checked through the real alerts:
# (a) a file-request notice goes only to client managers. Does it stop an
#     unrelated message alert a view-only client should get in the same
#     conversation?
# (b) a person who already read the conversation: does that stop the email
#     for a new request?
# The capture transport keeps every email here; none is sent.
RSpec.describe "File request alerts beside message alerts", :portal_notifications do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization, name: "Example Ledger Partners") }
  let(:company) { create(:company, organization: organization, name: "Example Taro Cafe") }
  let(:staff) { create(:user, company: company, organization: organization, role: "accountant") }
  let(:thread) { create(:client_portal_thread, company: company) }
  let!(:manager) { client_user!("manager") }
  let!(:viewer) { client_user!("viewer") }

  def client_user!(level)
    create(:user, company: company, organization: organization, role: "client", client_access_level: level).tap do |user|
      create(:company_assignment, user: user, company: company)
    end
  end

  # As staff posting a message does it (ClientPortalMessageActions).
  def staff_message!(body)
    create(:client_portal_message, client_portal_thread: thread, company: company, author: staff, body: body).tap do |message|
      PortalNotifications.message_created!(message)
    end
  end

  # As PortalFileRequests::Actions#create! does it: the request's own message, then its typed alert.
  def ask!(title)
    request = PortalFileRequest.create!(company: company, client_portal_thread: thread, title: title, category: "payroll_source",
      requested_by: staff, status: "requested", due_on: Date.new(2026, 12, 30))
    message = create(:client_portal_message, client_portal_thread: thread, company: company, author: staff,
      kind: "file_request", file_request: request, body: "Please send it")
    PortalNotifications.file_request_step!("file_requested", request: request, message: message)
    request
  end

  def dispatch!
    travel_to(3.minutes.from_now) { PortalNotifications::Dispatcher.run! }
  end

  def emails_to(user)
    captured_portal_emails.select { |email| Array(email[:to]).include?(user.email) }
  end

  def request_email?(email)
    email[:subject].include?("asked for a file")
  end

  def skip_reasons(user)
    PortalNotificationDelivery.where(user_id: user.id).where.not(skip_reason: nil).pluck(:skip_reason)
  end

  describe "(a) a request only managers hear about" do
    it "doesn't stop the viewer's alert for a message posted after it" do
      with_portal_email do
        ask!("Timesheet")
        staff_message!("Payday moves to Thursday this week")
        dispatch!

        expect(emails_to(viewer).size).to eq(1)
        expect(emails_to(viewer).none? { |email| request_email?(email) }).to be(true)
        expect(skip_reasons(viewer)).to be_empty
        expect(emails_to(manager).count { |email| request_email?(email) }).to eq(1)
      end
    end

    it "doesn't stop the viewer's alert for a message still waiting to send when the request comes" do
      with_portal_email do
        staff_message!("Payday moves to Thursday this week")
        ask!("Timesheet")
        dispatch!

        expect(emails_to(viewer).size).to eq(1)
        expect(emails_to(viewer).none? { |email| request_email?(email) }).to be(true)
        expect(skip_reasons(viewer)).to be_empty
        expect(emails_to(manager).count { |email| request_email?(email) }).to eq(1)
      end
    end
  end

  describe "(b) a conversation already read" do
    it "still emails a manager about a new request" do
      with_portal_email do
        first = staff_message!("Thanks for last week's files")
        dispatch!
        thread.mark_read_for!(manager, displayed_message_ids: [ first.id ])
        expect(thread.reload.unread_for?(manager)).to be(false)
        PortalNotifications::Transport.clear_captured!

        request = ask!("W-4")
        dispatch!

        sent = emails_to(manager).select { |email| request_email?(email) }
        expect(sent.size).to eq(1)
        expect(sent.sole[:text]).to include("request=#{request.id}")
        expect(PortalNotificationDelivery.joins(:portal_notification_event)
          .where(user_id: manager.id, portal_notification_events: { event_type: "file_requested" }).pluck(:status)).to eq([ "sent" ])
      end
    end
  end
end
