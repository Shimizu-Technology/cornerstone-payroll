# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Staff IRS TIN match results", type: :request do
  include W9SpecHelpers
  include EmployeeLinkHelpers

  let(:company) { create(:company) }
  let(:admin) do
    create(:user, role: :org_admin, name: "Tin Check Admin", company: company, organization: company.organization,
      clerk_id: "clerk_tin_admin")
  end
  let(:payroll_staff) { create(:user, role: :accountant, company: company, organization: company.organization, clerk_id: "clerk_tin_staff") }
  let(:client_manager) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: company,
      organization: company.organization, clerk_id: "clerk_tin_client")
  end
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)
  end
  let(:path) { "/api/v1/admin/employees/#{contractor.id}/tin_match_results" }

  before { stub_w9_fingerprint_key! }

  def headers(user)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  it "lets client configuration staff record a result and read the status, without returning a TIN or name" do
    get path, headers: headers(admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "status")).to eq("not_checked")
    version = response.parsed_body.dig("data", "subject_version")
    expect(version).to match(/\A[0-9a-f]{64}\z/)

    post path, params: { result: "mismatch", source: "irs_interactive", checked_on: "2026-06-01", subject_version: version },
      headers: headers(admin), as: :json
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("data", "status")).to eq("mismatch")
    expect(response.parsed_body.dig("data", "history").sole).to include("result" => "mismatch", "source" => "irs_interactive")
    # Hex digests (subject_version, etc.) can contain any 4 digits by chance; check the rest of the body.
    expect(response.body.gsub(/\b\h{64}\b/, "")).not_to include("1010", contractor.last_name)

    post path, params: { result: "maybe", source: "irs_interactive", checked_on: "2026-06-01" }, headers: headers(admin), as: :json
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "records a result only for the name and TIN staff looked up" do
    get path, headers: headers(admin)
    looked_up = response.parsed_body.dig("data", "subject_version")
    TenantScope.with_company(company.id) { contractor.update!(last_name: "Renamed") }

    post path, params: { result: "mismatch", source: "irs_interactive", checked_on: "2026-06-01", subject_version: looked_up },
      headers: headers(admin), as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "tin_match_subject_changed")
    current = response.parsed_body.dig("data", "subject_version")
    expect(current).to be_present
    expect(current).not_to eq(looked_up)

    post path, params: { result: "mismatch", source: "irs_interactive", checked_on: "2026-06-01" }, headers: headers(admin), as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(TenantScope.with_company(company.id) { EmployeeTinMatchResult.count }).to eq(0)

    post path, params: { result: "mismatch", source: "irs_interactive", checked_on: "2026-06-01", subject_version: current },
      headers: headers(admin), as: :json
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.dig("data", "status")).to eq("mismatch")
  end

  it "answers with the status of the worker as recorded, not as first read" do
    renamed_version = nil
    allow(TinMatchStatus).to receive(:record!).and_wrap_original do |original, **args, &block|
      # Another request renames the worker after this one loaded it; staff
      # looked up the new name.
      TenantScope.with_company(company.id) do
        Employee.where(id: contractor.id).update_all(last_name: "Renamed")
        renamed_version = TinMatchStatus.subject_version(contractor.reload)
      end
      original.call(**args.merge(subject_version: renamed_version), &block)
    end
    contractor

    post path, params: { result: "match", source: "irs_interactive", checked_on: "2026-06-01", subject_version: "stale" },
      headers: headers(admin), as: :json
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body.fetch("data")).to include("status" => "match", "subject_version" => renamed_version)
  end

  it "keeps showing the history when the comparison key is unavailable, and refuses to record" do
    TenantScope.with_company(company.id) do
      TinMatchStatus.record!(employee: contractor, subject_version: TinMatchStatus.subject_version(contractor), actor: admin,
        result: "mismatch", source: "irs_interactive", checked_on: Date.new(2026, 6, 1))
    end
    allow(Rails.application.credentials).to receive(:[]).with(:W9_TIN_FINGERPRINT_KEY_V1).and_return(nil)

    get path, headers: headers(admin)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("data")).to include("status" => "unavailable", "subject_version" => nil)
    expect(response.parsed_body.dig("data", "history").length).to eq(1)

    post path, params: { result: "match", source: "irs_interactive", checked_on: "2026-06-02", subject_version: "x" * 64 },
      headers: headers(admin), as: :json
    expect(response).to have_http_status(:service_unavailable)
  end

  it "refuses payroll staff without client configuration, and client logins" do
    post path, params: { result: "match", source: "irs_interactive", checked_on: "2026-06-01" }, headers: headers(payroll_staff), as: :json
    expect(response).to have_http_status(:forbidden)
    get path, headers: headers(client_manager)
    expect(response).to have_http_status(:forbidden)
    expect(TenantScope.with_company(company.id) { EmployeeTinMatchResult.count }).to eq(0)
  end

  it "answers 404 for another company's worker" do
    other = create(:company)
    stranger = create(:employee, company: other, employment_type: "contractor", contractor_type: "individual",
      ssn_encrypted: "899-43-7070")
    post "/api/v1/admin/employees/#{stranger.id}/tin_match_results",
      params: { result: "match", source: "irs_interactive", checked_on: "2026-06-01" }, headers: headers(admin), as: :json
    expect(response).to have_http_status(:not_found)
  end
end
