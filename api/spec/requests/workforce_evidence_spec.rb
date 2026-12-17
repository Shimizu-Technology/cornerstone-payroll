# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin retained workforce evidence (p5.01 / #897)", type: :request do
  include EmployeeLinkHelpers
  include WorkforceEvidenceHelpers

  let(:organization) { create(:organization) }
  let(:company) { aire_demo_company(name: "Retained Evidence Demo", organization: organization) }
  let(:owner) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_p501r_owner") }
  let(:firm_admin) { create(:user, role: :admin, organization: organization, company: company, clerk_id: "user_p501r_admin") }
  let(:manager) { create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_p501r_manager") }
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test") }
  let!(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15),
      pay_date: Date.new(2026, 11, 20), status: "draft")
  end
  let!(:snapshot) { retained_workforce_evidence!(company: company, owner: owner, employee: ana, pay_period: pay_period) }
  let(:base) { "/api/v1/admin/workforce_evidence" }
  let(:entry) { TenantScope.with_company(company.id) { ExternalWorkforceSnapshotRecord.find_by!(record_type: "time_entry", source_id: "501") } }

  def headers_for(user, target = company)
    bearer(user.clerk_id).merge("X-Company-Id" => target.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  it "answers 404, not 401 or 403, to anyone while the flag is off" do
    with_archive_flag(nil) do
      get "#{base}/records/#{entry.id}", headers: headers_for(manager)
      expect(response).to have_http_status(:not_found)
      expect(response.headers["Cache-Control"]).to include("no-store")
      post "#{base}/holds", params: { scope_kind: "company", reason: "Litigation hold for the AIRE archive" }.to_json,
        headers: headers_for(manager)
      expect(response).to have_http_status(:not_found)
      get "#{base}/search", headers: { "X-Company-Id" => company.id.to_s }
      expect(response).to have_http_status(:not_found)
    end
  end

  it "stays dark: 404 for every route unless WORKFORCE_EVIDENCE_ARCHIVE_ENABLED is exactly true" do
    [ nil, "false", "1", "TRUE" ].each do |value|
      with_archive_flag(value) do
        get "#{base}/search", params: { employee_id: ana.id }, headers: headers_for(firm_admin)
        expect(response).to have_http_status(:not_found), value.inspect
        expect(response.headers["Cache-Control"]).to include("no-store")
        get "#{base}/records/#{entry.id}", headers: headers_for(firm_admin)
        expect(response).to have_http_status(:not_found)
        post "#{base}/holds", params: { scope_kind: "company", reason: "Litigation hold for the AIRE archive" }.to_json, headers: headers_for(firm_admin)
        expect(response).to have_http_status(:not_found)
      end
    end
    expect(TenantScope.with_company(company.id) { ExternalWorkforceEvidenceHold.count }).to eq(0)
  end

  context "with the archive switched on" do
    around { |example| with_archive_flag { example.run } }

    it "lets a records owner restore, search, open, hold, check, release and clear evidence, all no-store" do
      get "#{base}/snapshots/#{snapshot.id}/restore", headers: headers_for(firm_admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("intact" => true, "legacy_service_calls" => 0)

      get "#{base}/search", params: { employee_id: ana.id, pay_period_id: pay_period.id }, headers: headers_for(firm_admin)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.parsed_body.fetch("records").pluck("id")).to include(entry.id)
      expect(response.parsed_body).to include("payment_authority" => false)

      get "#{base}/records/#{entry.id}", headers: headers_for(firm_admin)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body.dig("record", "canonical_payload")).to eq(entry.canonical_payload)
      expect(body.dig("source_revisions", "revisions").pluck("source_id")).to eq(%w[901 902])

      post "#{base}/holds", params: { scope_kind: "employee", employee_id: ana.id, reason: "Wage claim filed with GDOL" }.to_json,
        headers: headers_for(firm_admin)
      expect(response).to have_http_status(:created)
      hold_id = response.parsed_body.dig("hold", "id")

      get "#{base}/snapshots/#{snapshot.id}/retention", headers: headers_for(firm_admin)
      expect(response.parsed_body).to include("expirable" => false, "covering_hold_ids" => [ hold_id ])
      post "#{base}/snapshots/#{snapshot.id}/expire", headers: headers_for(firm_admin)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "evidence_on_hold", "hold_ids" => [ hold_id ])

      post "#{base}/holds/#{hold_id}/release", params: { reason: "GDOL claim withdrawn in writing" }.to_json, headers: headers_for(firm_admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("hold", "active")).to be(false)
      post "#{base}/snapshots/#{snapshot.id}/expire", headers: headers_for(firm_admin)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "retention_not_elapsed")

      get "#{base}/holds", params: { include_released: "true" }, headers: headers_for(firm_admin)
      expect(response.parsed_body.fetch("holds").sole).to include("id" => hold_id, "active" => false)
      actions = TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id).pluck(:action) }
      expect(actions).to include("external_workforce_history#evidence_searched", "external_workforce_history#evidence_retrieved",
        "external_workforce_history#evidence_hold_placed", "external_workforce_history#evidence_hold_released")
    end

    it "refuses staff without records access and another company's admin" do
      get "#{base}/records/#{entry.id}", headers: headers_for(manager)
      expect(response).to have_http_status(:forbidden)
      expect(response.headers["Cache-Control"]).to include("no-store")
      post "#{base}/holds", params: { scope_kind: "company", reason: "Litigation hold for the AIRE archive" }.to_json, headers: headers_for(manager)
      expect(response).to have_http_status(:forbidden)

      other = aire_demo_company(name: "Other Demo")
      other_admin = create(:user, role: :org_admin, organization: other.organization, company: other, clerk_id: "user_p501r_other")
      get "#{base}/records/#{entry.id}", headers: headers_for(other_admin, other)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to include("code" => "record_not_found")
      get "#{base}/records/#{entry.id}", headers: headers_for(other_admin, company)
      expect(response.status).to be_in([ 403, 404 ])
      expect(TenantScope.with_company(company.id) { ExternalWorkforceEvidenceHold.count }).to eq(0)
    end

    it "answers 404 for a company the gate keeps closed before any role check, and 403 to that role once it is open" do
      allow(Timekeeping::Retirement::WorkforceEvidenceGate).to receive(:enabled?).and_return(false)
      get "#{base}/records/#{entry.id}", headers: headers_for(manager)
      expect(response).to have_http_status(:not_found)
      expect(response.headers["Cache-Control"]).to include("no-store")

      allow(Timekeeping::Retirement::WorkforceEvidenceGate).to receive(:enabled?).and_return(true)
      get "#{base}/records/#{entry.id}", headers: headers_for(manager)
      expect(response).to have_http_status(:forbidden)
    end

    it "explains a bad hold or filter without saving anything" do
      post "#{base}/holds", params: { scope_kind: "company", reason: "short" }.to_json, headers: headers_for(firm_admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "hold_invalid")
      get "#{base}/search", params: { record_type: "payroll_items" }, headers: headers_for(firm_admin)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "filter_invalid")
    end
  end
end
