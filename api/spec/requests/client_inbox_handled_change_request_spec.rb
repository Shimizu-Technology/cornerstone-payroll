# frozen_string_literal: true

require "rails_helper"

# Dec 29 blind test: after the payroll was sent again, the client's change
# request is handled; the Inbox says why and when, and what waits on the client.
RSpec.describe "Inbox: a change request handled by sending the payroll again", type: :request do
  let!(:company) { create(:company, client_payroll_approval_required: true) }
  let!(:staff) { create(:user, company: company, role: "manager") }
  let!(:client) { create(:user, company: company, role: "client", name: "Pat Manager") }
  let!(:period) { create(:pay_period, :calculated, company: company) }
  let!(:employee) { create(:employee, company: company) }
  let!(:item) { create(:payroll_item, company: company, employee: employee, pay_period: period, gross_pay: 1_200, net_pay: 1_100) }
  let(:admin) { "/api/v1/admin/pay_periods/#{period.id}" }

  def review
    period.payroll_review_packages.current.first!
  end

  before do
    ensure_verified_test_tax_years(2024)
    create(:company_assignment, user: client, company: company)
    create(:company_assignment, user: staff, company: company)
    PortalNotificationRecipient.create!(company: company, user: staff)
    @actor = staff
    allow_any_instance_of(ApplicationController).to receive(:current_user) { @actor }
    allow_any_instance_of(ApplicationController).to receive(:current_company_id) { company.id }
    PayrollReview::RevisionService.new(pay_period: period, actor: staff).issue!
    staff_approve
  end

  def staff_approve
    @actor = staff
    post "#{admin}/approve"
    expect(response).to have_http_status(:ok), response.body
  end

  def ask_for_change
    @actor = client
    post "/api/v1/client/pay_periods/#{period.id}/request_changes", params: { revision_id: review.id, note: "Add two hours for Sam" }
    expect(response).to have_http_status(:ok), response.body
  end

  def inbox(status)
    @actor = staff
    get "/api/v1/admin/client_inbox", params: { status: status, kind: "payroll_review" }
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("data")
  end

  def counts(**params)
    @actor = staff
    get "/api/v1/admin/client_inbox/counts", params: { include_waiting_on_client: "true", **params }
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  it "keeps showing a published review that still needs client approval across two years" do
    period.update_columns(start_date: Date.new(2024, 12, 27), end_date: Date.new(2025, 1, 2), client_approval_retained: true)
    company.update_columns(client_payroll_approval_required: false)

    expect(counts.fetch("waiting_on_client")).to contain_exactly(include(
      "id" => "payroll_review:#{review.id}", "pay_period_id" => period.id,
      "title" => "Payroll Dec 27, 2024 – Jan 2, 2025"
    ))
  end

  it "lists what waits on the client, says why a request was handled, and when" do
    sent = counts.fetch("waiting_on_client")
    expect(sent).to contain_exactly(include("kind" => "payroll_review", "company_id" => company.id, "pay_period_id" => period.id,
      "detail" => "Sent for the client's approval"))

    ask_for_change
    asked = review
    expect(inbox("waiting").sole).to include("id" => asked.id, "state_label" => "Changes requested")
    expect(counts.fetch("waiting_on_client")).to be_empty

    # The firm takes the payroll back to make the change.
    PayPeriodLifecycleService.new(pay_period: period.reload, actor: staff).unapprove!(reason: "Making the client's change")
    taken_back = inbox("handled").find { |row| row["id"] == asked.id }
    expect(taken_back).to include("state_label" => "Changes requested · Handled: your firm took the payroll back to make changes")
    expect(taken_back["handled_at"]).to be_present

    # Recalculated with the change and sent again.
    @actor = staff
    post "#{admin}/run_payroll", params: { employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 82, overtime: 0 } } }, as: :json
    expect(response).to have_http_status(:ok), response.body
    staff_approve
    newer = review
    handled = inbox("handled").find { |row| row["id"] == asked.id }
    expect(handled).to include("state_label" => "Changes requested · Handled: the payroll was sent to the client again",
      "handled_at" => newer.published_at.iso8601)
    expect(inbox("waiting")).to be_empty
    expect(counts.fetch("waiting_on_client").map { |entry| entry["pay_period_id"] }).to eq([ period.id ])
    expect(counts.fetch("data")).to include("unread_not_waiting" => 0)
  end
end
