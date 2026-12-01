# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Remittance recording access", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company) }
  let(:staff) { create(:user, company:, role: "accountant", clerk_id: "synthetic_payroll_staff") }
  let(:client) { create(:user, :with_client_assignment, company:, role: "client", clerk_id: "synthetic_payroll_client") }
  let(:endpoint) { "/api/v1/admin/remittance_recording" }
  let(:admin) { create(:user, company:, role: "org_admin") }

  def headers_for(user, company_id: company.id)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company_id.to_s)
  end

  def attest(headers, period)
    post "#{endpoint}/attest", headers:, params: {
      attestation: { pay_period_id: period.id, delivered_on: period.pay_date.iso8601, basis: "signed_receipts" }
    }, as: :json
  end

  let!(:activation) do
    ModuleSwitch.turn_on!(company, RemittanceSettlement::SWITCH_KEY, actor: admin, expected_id: nil,
      checks: { "payer" => "Synthetic payer approved" })
  end

  it "lets an authenticated payroll accountant read and attest" do
    period = create(:pay_period, :committed, company:)
    headers = headers_for(staff)
    get endpoint, headers: headers
    expect(response).to have_http_status(:ok), response.body
    attest(headers, period)
    expect(response).to have_http_status(:created), response.body
    expect(WageDeliveryAttestation.current.sole.attested_by).to eq(staff)
  end

  it "returns 403 to a client user even when recording is off" do
    get endpoint, headers: headers_for(client)
    expect(response).to have_http_status(:forbidden)
    ModuleSwitch.turn_off!(company, RemittanceSettlement::SWITCH_KEY, actor: admin, expected_id: activation.id,
      reason: "Pause recording")
    post "#{endpoint}/withdraw", headers: headers_for(client), params: {
      withdrawal: { settlement_id: 1, reason: "duplicate" }
    }, as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "rejects an inaccessible company selection and a foreign period" do
    foreign = create(:company)
    get endpoint, headers: headers_for(staff, company_id: foreign.id)
    expect(response).to have_http_status(:forbidden)
    foreign_period = create(:pay_period, :committed, company: foreign)
    attest(headers_for(staff), foreign_period)
    expect(response).to have_http_status(:not_found)
    expect(WageDeliveryAttestation.count).to eq(0)
  end

  it "returns the view-as read-only error for attempted writes" do
    reviewer = create(:user, company:, role: "super_admin", clerk_id: "synthetic_payroll_reviewer", view_as_allowed: true)
    headers = headers_for(reviewer)
    post "/api/v1/auth/view_as", headers:, params: {
      target_type: "client", target_id: client.id, reason: "Review the synthetic client experience."
    }, as: :json
    expect(response).to have_http_status(:created), response.body
    headers[ViewAsGrant::HEADER] = response.parsed_body.fetch("token")
    post endpoint, headers:, params: { settlement: { reference: "INVALID" } }, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("view_as_read_only")
    expect(RemittanceSettlement.count).to eq(0)
  end
end
