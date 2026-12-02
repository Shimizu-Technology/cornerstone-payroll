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
    expect(AuditLog.find_by!(action: "employee_w4#invalid", record_id: third.id).metadata)
      .to include("reinstated_request_id" => second.id)
  end

  it "omits a rejected predecessor from the invalidation audit" do
    first = submit("2026-01-05")
    latest = submit("2026-01-06")
    first.update!(status: :rejected, reviewed_by: admin, reviewed_at: Time.current)

    latest.reject!(actor: admin, invalid_reason: "identity_doubt", review_notes: nil)

    expect(first.reload).to be_rejected
    expect(AuditLog.find_by!(action: "employee_w4#invalid", record_id: latest.id).metadata)
      .not_to have_key("reinstated_request_id")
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

  it "queues a client manager’s own paper W-4 in a client-managed company" do
    allow_any_instance_of(CompanyFeatures).to receive(:client_managed_employee_lifecycle?).and_return(true)
    EmployeeAccountLink.create!(company: company, employee: employee, user: manager, status: "active")

    request = nil
    expect { request = submit("2026-01-05") }.not_to change(EmployeeW4Election, :count)
    expect(request).to be_a(EmployeeChangeRequest).and be_pending
  end

  it "locks the client's company assignment before checking write access" do
    assignment_lock = /SELECT .*"company_assignments".*FOR UPDATE/m
    queries = []
    callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(assignment_lock) }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { submit("2026-01-05") }

    expect(queries.size).to eq(1)
  end

  it "keeps a future hire’s first W-4 eligible when earlier payrolls are closed" do
    employee.update!(hire_date: Date.new(2026, 3, 1))
    [
      [ Date.new(2026, 1, 16), "committed" ],
      [ Date.new(2026, 2, 16), "approved" ]
    ].each do |pay_date, status|
      create(:pay_period, company: company, start_date: pay_date - 14, end_date: pay_date - 1, pay_date: pay_date)
        .update_columns(status: status)
    end

    request = submit("2026-01-05")
    review = request.w4_timing
    expect(review.default_target.effective_on).to eq(employee.hire_date)
    expect(review).not_to be_late_application(employee.hire_date)
    expect(review.conflict).to be_nil
  end
end
