# frozen_string_literal: true

require "rails_helper"

# The email the company's forms contacts get when a worker sends a W-4 or W-9:
# plain words, who sent which form and where to review it, nothing from the form.
RSpec.describe PortalNotifications::Email, "form received" do
  let(:company) { create(:company, name: "Harbor Finch Kitchen") }
  let(:employee) { create(:employee, company: company, first_name: "Rowan", last_name: "Synthetic") }

  def event_for(event_type, subject, status)
    PortalNotificationEvent.new(company: company, organization_id: company.organization_id, event_type: event_type,
      category: "payroll_updates", subject: subject, metadata: { "status" => status }, occurred_at: Time.current)
  end

  def email_for(event_type, subject, status)
    described_class.new(audience: "client", delivery_mode: "immediate", events: [ event_for(event_type, subject, status) ])
  end

  def w4_request(id, worker = employee)
    EmployeeChangeRequest.new(id: id, company: company, employee: worker, request_kind: "w4",
      proposed_changes: { "filing_status" => "married", "additional_withholding" => "125.00" })
  end

  def expect_no_form_data(email)
    text = "#{email.subject}\n#{email.text}\n#{email.html}"
    expect(text).not_to match(/married|filing jointly|125\.00|\d{3}-\d{2}-\d{4}/i)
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

  it "batches received forms apart from reviewed ones" do
    received = event_for("w4_status_changed", w4_request(101), "pending")
    reviewed = event_for("w4_status_changed", w4_request(102), "approved")
    expect(described_class.destination_group(received)).to eq([ :w4_received, company.id ])
    expect(described_class.destination_group(reviewed)).to eq([ :w4_status, company.id ])
    expect(described_class.destination_group(event_for("w9_status_changed", EmployeeW9ReviewRequest.new(company: company, employee: employee), "received")))
      .to eq([ :w9_received, company.id ])
  end

  it "counts several received W-4s in a digest and links to the reviews" do
    other = create(:employee, company: company, first_name: "Avery", last_name: "Sample")
    events = [ event_for("w4_status_changed", w4_request(101), "pending"), event_for("w4_status_changed", w4_request(102, other), "pending") ]
    email = described_class.new(audience: "client", delivery_mode: "digest", events: events)

    expect(email.subject).to eq("2 W-4s waiting for review — Harbor Finch Kitchen")
    expect(email.text).to include("2 employees signed a new Form W-4.")
    expect(email.text).not_to include("Cornerstone reviewed", "status updated")
    expect(email.html).to include("/companies/#{company.id}/employees/w4-reviews\"")
    expect_no_form_data(email)
  end

  it "reads a single received W-4 in a digest the same as an immediate one" do
    email = described_class.new(audience: "client", delivery_mode: "digest", events: [ event_for("w4_status_changed", w4_request(101), "pending") ])
    expect(email.subject).to eq("W-4 received — Harbor Finch Kitchen")
    expect_no_form_data(email)
  end

  it "gives a mixed older batch general copy and the employee list, whatever comes first" do
    received = event_for("w4_status_changed", w4_request(101), "pending")
    reviewed = event_for("w4_status_changed", w4_request(102), "approved")
    [ [ received, reviewed ], [ reviewed, received ] ].each do |events|
      email = described_class.new(audience: "client", delivery_mode: "digest", events: events)
      expect(email.subject).to eq("Tax form updates — Harbor Finch Kitchen")
      expect(email.text).not_to include("Cornerstone reviewed a Form W-4", "W-4 received")
      expect(email.html).to include("/companies/#{company.id}/employees\"")
      expect(email.html).not_to include("w4-reviews")
      expect_no_form_data(email)
    end
  end

  it "keeps no form data in a single received email" do
    expect_no_form_data(email_for("w4_status_changed", w4_request(101), "pending"))
  end

  it "keeps the status wording and the employee list for later status changes" do
    request = EmployeeChangeRequest.new(company: company, employee: employee, request_kind: "w4")
    email = email_for("w4_status_changed", request, "approved")

    expect(email.subject).to eq("W-4 status updated — Harbor Finch Kitchen")
    expect(email.html).to include("/companies/#{company.id}/employees\"")
  end
end
