# frozen_string_literal: true

require "rails_helper"

# The email the company's forms contacts get when a worker sends a W-4 or W-9:
# plain words, who sent which form and where to review it, nothing from the form.
RSpec.describe PortalNotifications::Email, "form received" do
  let(:company) { create(:company, name: "Harbor Finch Kitchen") }
  let(:employee) { create(:employee, company: company, first_name: "Rowan", last_name: "Synthetic") }

  def email_for(event_type, subject, status)
    event = PortalNotificationEvent.new(company: company, organization_id: company.organization_id, event_type: event_type,
      category: "payroll_updates", subject: subject, metadata: { "status" => status }, occurred_at: Time.current)
    described_class.new(audience: "client", delivery_mode: "immediate", events: [ event ])
  end

  it "says a W-4 was received, by whom, and links to the W-4 reviews" do
    request = EmployeeChangeRequest.new(company: company, employee: employee, request_kind: "w4",
      proposed_changes: { "filing_status" => "married" })
    email = email_for("w4_status_changed", request, "pending")

    expect(email.subject).to eq("W-4 received — Harbor Finch Kitchen")
    expect(email.text).to include("Rowan Synthetic signed a new Form W-4.", "waiting for review")
    expect(email.html).to include("/companies/#{company.id}/employees/w4-reviews\"")
    expect(email.text).not_to include("Married", "married", "Cornerstone reviewed")
  end

  it "says a W-9 was received, by whom, and links to the W-9 reviews" do
    employee.update_columns(employment_type: "contractor", contractor_type: "individual")
    review = EmployeeW9ReviewRequest.new(company: company, employee: employee)
    email = email_for("w9_status_changed", review, "received")

    expect(email.subject).to eq("W-9 received — Harbor Finch Kitchen")
    expect(email.text).to include("Rowan Synthetic sent a Form W-9.", "waiting for review")
    expect(email.html).to include("/companies/#{company.id}/employees/w9-reviews\"")
    expect(email.text).not_to include("status changed")
  end

  it "keeps the status wording and the employee list for later status changes" do
    request = EmployeeChangeRequest.new(company: company, employee: employee, request_kind: "w4")
    email = email_for("w4_status_changed", request, "approved")

    expect(email.subject).to eq("W-4 status updated — Harbor Finch Kitchen")
    expect(email.html).to include("/companies/#{company.id}/employees\"")
  end
end
