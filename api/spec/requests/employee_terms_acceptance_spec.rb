# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee terms acceptance at sign-in", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company, name: "Harbor Finch Bistro") }
  let(:worker) { create(:user, company: company, role: "portal_employee", clerk_id: "user_terms_worker") }
  let(:employee) { create(:employee, company: company, email: "terms.worker@example.test", email_verified_at: 1.day.ago) }
  let(:link) do
    EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active", activated_at: 1.day.ago)
  end
  let(:admin) { create(:user, company: company, organization: company.organization, role: :super_admin) }

  around do |example|
    previous = ENV["REQUIRE_MFA"]
    ENV["REQUIRE_MFA"] = "true"
    example.run
  ensure
    ENV["REQUIRE_MFA"] = previous
  end

  before do
    company.client_operating_profiles.create!(effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service",
      hours_source: "manual", employee_portal_enabled: true, options: {})
    activate_employee_app!(company)
    # Signed up on the terms in effect then.
    EmployeeLinks.audit!(link, "sign_up_started", user: worker, metadata: { terms_version: EmployeeLinkHelpers::TEST_TERMS_VERSION })
  end

  def employee_headers
    bearer(worker.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Employee-Link-Id" => link.id.to_s)
  end

  def publish_terms!(body)
    text = EmployeeLegalText.create!(kind: "terms", title: "Employee App Terms", body: body, created_by: admin)
    EmployeeLegalTexts::Publish.call(text: text, effective_on: PayrollBusinessClock.today, review_status: "pending",
      review_notes: nil, actor: admin)
    EmployeeTermsVersion.current
  end

  def context_terms
    get "/api/v1/employee/context", headers: employee_headers
    expect(response).to have_http_status(:ok)
    response.parsed_body["terms"]
  end

  it "asks again after a new version takes effect, records the answer, and keeps the earlier acceptance" do
    expect(context_terms).to include("version" => EmployeeLinkHelpers::TEST_TERMS_VERSION, "accepted" => true)

    current = publish_terms!("## Terms\n\nUpdated wording.")
    expect(context_terms).to include("version" => current.version, "accepted" => false, "terms_url" => "/legal/terms/1")

    post "/api/v1/employee/terms_acceptance", params: { terms_version: current.version }, headers: employee_headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("terms", "accepted")).to be(true)
    expect(context_terms).to include("accepted" => true)

    accepted = AuditLog.where(record_type: EmployeeLinks::AUDIT_RECORD_TYPE, record_id: link.id)
      .where("metadata ? 'terms_version'").order(:created_at, :id)
    expect(accepted.map { |log| [ log.action, log.metadata["terms_version"], log.user_id ] }).to eq([
      [ "employee_links#sign_up_started", EmployeeLinkHelpers::TEST_TERMS_VERSION, worker.id ],
      [ "employee_links#terms_accepted", current.version, worker.id ]
    ])

    # Once is enough: the same answer again adds nothing.
    post "/api/v1/employee/terms_acceptance", params: { terms_version: current.version }, headers: employee_headers, as: :json
    expect(accepted.reload.count).to eq(2)

    row = TenantScope.with_company(company.id) { EmployeeAppStatusReport.new(company).send(:rows_for, [ employee ]).sole }
    expect(row[:terms]).to include(version: current.version, current: true)
  end

  it "refuses an acceptance for a version that is no longer in effect" do
    stale = EmployeeTermsVersion.current.version
    publish_terms!("## Terms\n\nNewest wording.")
    post "/api/v1/employee/terms_acceptance", params: { terms_version: stale }, headers: employee_headers, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "terms_updated")
    expect(context_terms).to include("accepted" => false)
  end

  it "asks sign-up for the newest version" do
    current = publish_terms!("## Terms\n\nSign-up wording.")
    get "/api/v1/public/employee_terms"
    expect(response.parsed_body).to include("version" => current.version, "terms_url" => "/legal/terms/1")

    post "/api/v1/employee/activation", params: { terms_version: EmployeeLinkHelpers::TEST_TERMS_VERSION }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "terms_updated")
  end
end
