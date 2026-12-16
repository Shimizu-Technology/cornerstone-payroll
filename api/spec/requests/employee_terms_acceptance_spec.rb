# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee terms acceptance at sign-in", :terms_gate, type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company, name: "Harbor Finch Bistro") }
  let(:worker) { create(:user, company: company, role: "portal_employee", clerk_id: "user_terms_worker") }
  let(:employee) { create(:employee, company: company, email: "terms.worker@example.test", email_verified_at: 1.day.ago) }
  let(:link) do
    EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active", activated_at: 1.day.ago)
  end
  let(:admin) { create(:user, company: company, organization: company.organization, role: :super_admin) }
  let(:profile_options) { {} }

  around do |example|
    previous = ENV["REQUIRE_MFA"]
    ENV["REQUIRE_MFA"] = "true"
    example.run
  ensure
    ENV["REQUIRE_MFA"] = previous
  end

  before do
    company.client_operating_profiles.create!(effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service",
      hours_source: "manual", employee_portal_enabled: true, options: profile_options)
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
    expect(context_terms).to include("version" => current.version, "accepted" => false, "terms_url" => "/legal/terms/1",
      "changed_documents" => [ "terms" ])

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

  it "reports privacy-only changes when a new version updates only the Privacy Notice URL" do
    prior = EmployeeTermsVersion.create!(
      version: "2026-12-13",
      status: "approved",
      terms_url: "/legal/employee-terms-2026-12-11.html",
      privacy_url: "/legal/employee-privacy-2026-12-13.html",
      published_at: 2.hours.ago
    )
    EmployeeLinks.audit!(link, EmployeeTermsAcceptance::ACTION, user: worker, metadata: { terms_version: prior.version })
    expect(context_terms).to include("version" => "2026-12-13", "accepted" => true, "changed_documents" => [])

    EmployeeTermsVersion.create!(
      version: "2026-12-15",
      status: "approved",
      terms_url: "/legal/employee-terms-2026-12-11.html",
      privacy_url: "/legal/employee-privacy-2026-12-15.html",
      published_at: 1.hour.ago
    )
    expect(context_terms).to include(
      "version" => "2026-12-15",
      "accepted" => false,
      "terms_url" => "/legal/employee-terms-2026-12-11.html",
      "privacy_url" => "/legal/employee-privacy-2026-12-15.html",
      "changed_documents" => [ "privacy" ]
    )
  end

  describe "server-side gate" do
    def expect_terms_required
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "terms_acceptance_required")
    end

    it "refuses the rest of the employee API until the new version is accepted" do
      current = publish_terms!("## Terms\n\nGate wording.")
      [ "/api/v1/employee/statements", "/api/v1/employee/tax_forms", "/api/v1/employee/profile", "/api/v1/employee/help" ].each do |path|
        get path, headers: employee_headers
        expect_terms_required
      end
      post "/api/v1/employee/delivery_consents/keep_paper", params: { kind: "w2gu" }, headers: employee_headers, as: :json
      expect_terms_required

      # Only the context read and the acceptance itself stay open.
      expect(context_terms).to include("accepted" => false)
      post "/api/v1/employee/terms_acceptance", params: { terms_version: current.version }, headers: employee_headers, as: :json
      expect(response).to have_http_status(:ok)
      get "/api/v1/employee/help", headers: employee_headers
      expect(response).to have_http_status(:ok)
    end

    it "lets a former employee keep read-only access under the terms they accepted" do
      link.update!(status: "former", former_at: Time.current, former_access_until: 30.days.from_now,
        former_profile_access_until: 30.days.from_now)
      publish_terms!("## Terms\n\nAfter they left.")
      get "/api/v1/employee/help", headers: employee_headers
      expect(response).to have_http_status(:ok)
      get "/api/v1/employee/context", headers: employee_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).not_to have_key("terms")
    end

    it "asks once for each employer, since each employer's records hold the acceptance" do
      other_company = create(:company, name: "Reef Line Cafe")
      other_company.client_operating_profiles.create!(effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service",
        hours_source: "manual", employee_portal_enabled: true, options: {})
      activate_employee_app!(other_company)
      other_employee = create(:employee, company: other_company, email: "terms.worker@example.test", email_verified_at: 1.day.ago)
      other_link = EmployeeAccountLink.create!(user: worker, company: other_company, employee: other_employee, status: "active", activated_at: 1.day.ago)
      current = publish_terms!("## Terms\n\nTwo employers.")

      post "/api/v1/employee/terms_acceptance", params: { terms_version: current.version }, headers: employee_headers, as: :json
      expect(response).to have_http_status(:ok)
      other_headers = employee_headers.merge("X-Employee-Link-Id" => other_link.id.to_s)
      get "/api/v1/employee/context", headers: other_headers
      expect(response.parsed_body.dig("terms", "accepted")).to be(false)
      get "/api/v1/employee/help", headers: other_headers
      expect_terms_required
    end

    it "neither gates nor lets a Clerk act (impersonation) session agree for the employee" do
      current = publish_terms!("## Terms\n\nImpersonated.")
      act_headers = bearer(worker.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, act: { "sub" => "user_support_staff" })
        .merge("X-Employee-Link-Id" => link.id.to_s)
      get "/api/v1/employee/context", headers: act_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).not_to have_key("terms")
      get "/api/v1/employee/help", headers: act_headers
      expect(response).to have_http_status(:ok)
      post "/api/v1/employee/terms_acceptance", params: { terms_version: current.version }, headers: act_headers, as: :json
      expect(response).to have_http_status(:not_found)
      expect(AuditLog.where(action: "employee_links#terms_accepted")).not_to exist
    end

    context "in a support view" do
      let(:company) { create(:company, name: "Harbor Finch Bistro", subdomain_slug: "terms-support") }
      let(:origin) { "https://terms-support.shimizu-technology.com" }
      let(:profile_options) { { "subdomain_enabled" => true } }

      it "never gates or records acceptance" do
        publish_terms!("## Terms\n\nSupport view.")
        support = create(:user, company: company, organization: company.organization, role: :super_admin,
          view_as_allowed: true, clerk_id: "user_terms_support")
        token = SecureRandom.urlsafe_base64(32)
        ViewAsGrant.create!(company: company, staff_user: support, target_employee: employee,
          token_digest: Digest::SHA256.hexdigest(token), reason: "Synthetic support check", mode: "view_only", expires_at: 30.minutes.from_now)
        support_headers = bearer(support.clerk_id, azp: origin, fva: [ 0, 1 ], two_factor_enabled: true)
          .merge("Origin" => origin, "X-Employee-Link-Id" => link.id.to_s, ViewAsGrant::HEADER => token)

        get "/api/v1/employee/context", headers: support_headers
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).not_to have_key("terms")
        get "/api/v1/employee/help", headers: support_headers
        expect(response).to have_http_status(:ok), response.body
        post "/api/v1/employee/terms_acceptance", params: { terms_version: EmployeeTermsVersion.current.version },
          headers: support_headers, as: :json
        expect(response.status).to be >= 400
        expect(AuditLog.where(action: "employee_links#terms_accepted")).not_to exist
      end
    end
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
