# frozen_string_literal: true

require "rails_helper"

RSpec.describe W4ReviewSubmission do
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company, hire_date: Date.new(2026, 1, 1)) }
  let(:manager) { create(:user, :with_client_assignment, company: company, organization: company.organization, role: "client") }
  let(:admin) { create(:user, company: company, organization: company.organization, role: "org_admin") }

  before do
    ModuleSwitch.turn_on!(company, "hr.w4_summary", actor: admin, expected_id: nil)
    ModuleSwitch.turn_on!(company, "hr.w4_digital", actor: admin, expected_id: nil,
      checks: { "staff_script" => "Staff walkthrough passed" },
      session_claims: { "sub" => admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 1 ], "two_factor_enabled" => true })
  end

  def submit(day)
    described_class.call!(employee: employee, actor: manager, attributes: {
      filing_status: "married", w4_form_version: 2026, w4_signed_on: day, received_on: day,
      w4_original_holder: "client_office", w4_original_location: "Synthetic W-4 binder"
    })
  end

  it "keeps the non-W-4 pending slot independent and reinstates only the immediately replaced request" do
    first = submit("2026-01-05")
    address = create(:employee_change_request, company: company, employee: employee, requested_by: manager,
      proposed_changes: { address_line1: "123 Synthetic Lane" }, original_values: { address_line1: employee.address_line1 })
    second = submit("2026-01-06")
    third = submit("2026-01-07")

    expect(first.reload).to be_superseded
    expect(second.reload).to be_superseded
    expect(address.reload).to be_pending
    expect(third.reviewable_by?(manager)).to be(false)
    third.reject!(actor: admin, invalid_reason: "identity_doubt", review_notes: nil)

    expect(second.reload).to be_pending
    expect(second.w4_timing.due_on).to eq(Date.new(2026, 1, 6))
    expect(first.reload).to be_superseded
    expect(address.reload).to be_pending
  end

  it "rejects a link from a different worker even within the same company" do
    submission = submit("2026-01-05")
    wrong_link = EmployeeAccountLink.create!(company: company, employee: create(:employee, company: company), user: manager, status: "active")
    invalid = submission.dup
    invalid.requested_by = wrong_link.user
    invalid.requested_by_link = wrong_link
    expect(invalid).not_to be_valid
    expect(invalid.errors[:requested_by_link]).to be_present
  end
  it "requires confirmation of the current election when withholding changed after submission" do
    request = submit("2026-01-05")
    original = employee.employee_w4_elections.create!(company: company, filing_status: "single", source: "staff",
      effective_on: Date.new(2026, 1, 4), w4_form_version: 2026, reason: "Intervening synthetic election")
    date = request.w4_timing.default_target.effective_on

    expect { request.apply!(actor: admin, effective_on: date) }.to raise_error(W4ReviewDecision::Conflict, /Withholding changed/)
    expect(request.reload).to be_pending
    expect(request.apply!(actor: admin, effective_on: date, confirmed_election_id: original.id)).to have_attributes(
      employee_change_request_id: request.id, filing_status: "married"
    )
  end
end
