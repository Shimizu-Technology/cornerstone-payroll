# frozen_string_literal: true

require "rails_helper"

RSpec.describe NotifyDueW4ReviewsJob do
  include ActiveSupport::Testing::TimeHelpers
  include W4ReviewSpecHelpers

  it "queues one staff reminder for the apply-by payroll without exposing entries" do
    company = create(:company)
    admin = create(:user, company: company, organization: company.organization, role: :org_admin, clerk_id: "w43_reminders_admin")
    client = create(:user, :with_client_assignment, company: company, organization: company.organization, role: :client)
    employee = create(:employee, company: company, hire_date: Date.new(2026, 1, 1))
    travel_to(Time.utc(2026, 3, 2, 0)) do
      enable_w4_review!(company, admin)
      request = W4ReviewSubmission.call!(employee: employee, actor: client,
        attributes: paper_w4(received_on: "2026-03-01", additional_withholding: "43.21"))
      2.times { described_class.perform_now }
      events = PortalNotificationEvent.where(subject: request, event_type: "w4_review_due")
      expect(events.count).to eq(1)
      expect(events.sole.metadata).to be_empty
      email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "digest", events: [ events.sole ])
      expect(email.text).to include("/employees/w4-reviews")
      expect(email.text).not_to include("43.21", employee.full_name)
    end
  end
end
