# frozen_string_literal: true

require "rails_helper"

# Onboarding slice 3: client manager W-4 and W-9 review (spec v5 §4, §5, §8.1,
# acceptance tests 11, 14, 19 and 20).
RSpec.describe "Client manager form reviews", type: :request do
  include W9SpecHelpers
  include W4ReviewSpecHelpers
  include EmployeeLinkHelpers
  include EmployeeLifecyclePr4Helpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization, clerk_id: "clerk_s3_admin") }
  let(:manager) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: company,
      organization: company.organization, clerk_id: "clerk_s3_manager", name: "Manager One")
  end
  let(:second_manager) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: company,
      organization: company.organization, clerk_id: "clerk_s3_manager_two", name: "Manager Two")
  end
  let(:viewer) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "viewer", company: company,
      organization: company.organization, clerk_id: "clerk_s3_viewer")
  end
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      first_name: "Casey", last_name: "Synthetic", email: "casey@example.test",
      ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
  end
  let(:worker) { create(:employee, company: company, hire_date: Date.new(2026, 1, 1), ssn_encrypted: "900-43-1010") }
  let(:w9_endpoint) { "/api/v1/client/w9_reviews" }
  let(:w4_endpoint) { "/api/v1/client/w4_reviews" }

  before do
    allow(Rails.application.credentials).to receive(:[]).and_call_original
    {
      W9_TIN_FINGERPRINT_KEY_V1: "synthetic-w9-spec-fingerprint-key",
      W9_OTP_HMAC_KEY: "synthetic-w9-spec-otp-hmac-key",
      W4_SSN_FINGERPRINT_KEY_V1: "synthetic-w4-spec-fingerprint-key"
    }.each { |key, value| allow(Rails.application.credentials).to receive(:[]).with(key).and_return(value) }
  end

  def headers(user, fva: [ 0, 0 ], two_factor_enabled: true, **claims)
    bearer(user.clerk_id, fva: fva, two_factor_enabled: two_factor_enabled, **claims).merge("X-Company-Id" => company.id.to_s)
  end

  def client_portal!(mode: :approval_first, manager_actions: {}, app_access: false, enabled: true)
    client_portal = { "manager_actions" => manager_actions.transform_keys(&:to_s), "manager_app_access" => app_access }
    if mode == :client_managed
      unlock_lifecycle_mode!
      client_portal["employee_lifecycle_mode"] = "client_managed"
      create_client_managed_profile!(company, options: { "client_portal" => client_portal })
    else
      ClientOperatingProfile.create!(
        ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: Date.new(2026, 1, 1))
          .merge(client_portal_enabled: enabled, options: { "client_portal" => client_portal })
      )
    end
  end

  def form_modules_on!
    TenantScope.with_company(company.id) do
      enable_w9_digital!(company, admin)
      enable_signed_form_uploads!(company, admin)
      enable_w4_review!(company, admin)
    end
  end

  def form_requests_on!
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil)
      ModuleSwitch.turn_on!(company, ModuleSwitch::FORM_REQUESTS_KEY, actor: admin, expected_id: nil,
        checks: { "manager_two_step" => "Synthetic managers set up", "manager_walkthrough" => "Synthetic walkthrough passed" },
        session_claims: second_factor_claims(admin))
    end
  end

  def open_gates!(**profile)
    client_portal!(**profile)
    form_modules_on!
    form_requests_on!
  end

  def upload_paper_w9!(employee = contractor, actor: manager)
    post "/api/v1/client/employees/#{employee.id}/w9/paper_upload",
      params: { file: synthetic_pdf_upload, received_on: PayrollBusinessClock.today.iso8601, legibility_confirmed: true },
      headers: headers(actor)
    expect(response).to have_http_status(:created), response.body
    TenantScope.with_company(company.id) { EmployeeW9ReviewRequest.find(response.parsed_body.dig("data", "review_request_id")) }
  end

  def signed_w4_request!(employee = worker)
    TenantScope.with_company(company.id) do
      signer = create(:user, role: :portal_employee, company: company, organization: company.organization)
      link = EmployeeAccountLink.create!(company: company, employee: employee, user: signer, status: "active")
      ceremony = W4CeremonyVersion.create!(company: company, version: "synthetic-#{SecureRandom.hex(3)}", text: "Synthetic ceremony")
      W4ReviewSubmission.signed!(employee: employee, actor: signer, link: link) do |locked|
        synthetic_w4_signature!(employee: locked, user: signer, link: link, ceremony: ceremony,
          signed_on: PayrollBusinessClock.today.iso8601)
      end
    end
  end

  def apply_paper_w9!(review, actor:)
    get "#{w9_endpoint}/#{review.id}", headers: headers(actor)
    expect(response).to have_http_status(:ok), response.body
    profile = response.parsed_body.dig("data", "paper_profile")
    post "#{w9_endpoint}/#{review.id}/apply", params: { profile_matches_scan: true, profile_version: profile.fetch("version") },
      headers: headers(actor), as: :json
  end

  def esigned_w9!(employee, name:)
    TenantScope.with_company(company.id) do
      ceremony = W9CeremonyVersion.where(status: "approved").first || create_approved_w9_ceremony!
      invite = W9InviteService.create!(company: company, employee: employee, actor: admin,
        recipient_email: employee.email, email_binding_confirmed: true).invite
      verified = verify_w9_code!(invite, send_w9_code!(invite))
      args = {
        company: company, employee: employee, entries: synthetic_w9_entries("line1_name" => name),
        ceremony_version_id: ceremony.id, invite: verified.invite, auth_method: "invite_email_otp",
        session_ref_sha256: verified.invite.otp_session_digest, ip_address: "127.0.0.1", user_agent: "RSpec"
      }
      preview = W9SigningService.new(**args).preview!
      W9SigningService.new(**args, payload_sha256: preview.fetch(:payload_sha256), preview_token: preview.fetch(:preview_token),
        typed_name: name).call!.review_request
    end
  end

  def count_queries_on(table)
    count = 0
    callback = ->(*, payload) { count += 1 if payload[:sql].include?(%("#{table}")) && payload[:sql].start_with?("SELECT") }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    count
  end

  def apply_w4!(request, actor:, endpoint: w4_endpoint)
    get "#{endpoint}/#{request.id}", headers: headers(actor)
    expect(response).to have_http_status(:ok), response.body
    starting_on = response.parsed_body.dig("data", "timing", "default_effective_on")
    post "#{endpoint}/#{request.id}/apply", params: { effective_on: starting_on }, headers: headers(actor), as: :json
  end

  def open_items(employee)
    TenantScope.with_company(company.id) do
      EmployeeVerificationItem.where(company_id: company.id, employee_id: employee.id).open_items.affecting_pay.to_a
    end
  end

  def unverified_at_commit(employee)
    TenantScope.with_company(company.id) do
      today = PayrollBusinessClock.today
      period = create(:pay_period, company: company, start_date: today - 13, end_date: today, pay_date: today + 5)
      create(:payroll_item, company: company, pay_period: period, employee: employee)
      PayPeriodUnverifiedChanges.new(period).relation.where(employee_id: employee.id).pluck(:event_kind)
    end
  end

  describe "test 20: both gates off" do
    it "answers the new client review routes as if they didn't exist, and changes nothing else for the client" do
      client_portal!
      form_modules_on!

      [ manager, viewer ].each do |user|
        [ w9_endpoint, w4_endpoint ].each do |endpoint|
          get endpoint, headers: headers(user)
          expect(response).to have_http_status(:not_found)
          expect(response.parsed_body).to eq("error" => "Not found", "code" => "module_switched_off")
        end
      end

      review = upload_paper_w9!
      get "#{w9_endpoint}/#{review.id}", headers: headers(manager)
      expect(response).to have_http_status(:not_found)
      post "#{w9_endpoint}/#{review.id}/apply", params: { profile_matches_scan: true }, headers: headers(manager), as: :json
      expect(response).to have_http_status(:not_found)

      TenantScope.with_company(company.id) do
        expect(ClientManagerPolicy.permissions(manager, company).values).to all(be(false))
        expect(review.reload.reviewable_by?(manager)).to be(false)
        expect { W9ReviewDecision.new(review_request: review, actor: manager).apply!(profile_matches_scan: true) }
          .to raise_error(W9ReviewDecision::AccessDenied)
      end
      expect(open_items(contractor)).to be_empty

      # Staff review is unchanged, and a staff Apply records no item.
      get "/api/v1/admin/w9_reviews/#{review.id}", headers: headers(admin)
      expect(response).to have_http_status(:ok)
      version = response.parsed_body.dig("data", "paper_profile", "version")
      post "/api/v1/admin/w9_reviews/#{review.id}/apply", params: { profile_matches_scan: true, profile_version: version },
        headers: headers(admin), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(open_items(contractor)).to be_empty
    end

    it "keeps the gate shut while the client portal is off, even with hr.form_requests on" do
      client_portal!(enabled: false)
      form_modules_on!
      form_requests_on!

      get w9_endpoint, headers: headers(manager)
      expect(response).to have_http_status(:not_found)
      expect(TenantScope.with_company(company.id) { ClientManagerPolicy.permissions(manager, company).values }).to all(be(false))
    end
  end

  describe "test 14: manager Apply records a verification item, staff Apply doesn't" do
    %i[approval_first client_managed].each do |mode|
      it "records contractor_tax_change for a manager's paper W-9 Apply in #{mode} mode" do
        open_gates!(mode: mode)
        review = upload_paper_w9!

        get w9_endpoint, headers: headers(manager)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("data").map { |row| row.fetch("id") }).to eq([ review.id ])
        expect(response.parsed_body.fetch("permissions")).to include("review_w9" => true, "review_w4" => true, "full_form_copy" => true)

        apply_paper_w9!(review, actor: manager)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("data", "status")).to eq("applied")
        expect(contractor.reload.w9_on_file).to be(true)

        items = open_items(contractor)
        expect(items.map(&:event_kind)).to eq([ "contractor_tax_change" ])
        expect(items.first).to have_attributes(affects_pay: true, source_actor_id: manager.id)
        expect(unverified_at_commit(contractor)).to eq([ "contractor_tax_change" ])
      end

      it "records w4_change for a manager's W-4 Apply once signer evidence exists, in #{mode} mode" do
        open_gates!(mode: mode)
        request = signed_w4_request!
        # Slice 4a records signer evidence; until then managers can't apply (test 19).
        allow_any_instance_of(EmployeeW4Signature).to receive(:signer_evidence_recorded?).and_return(true) # rubocop:disable RSpec/AnyInstance

        apply_w4!(request, actor: manager)
        expect(response).to have_http_status(:ok), response.body
        expect(open_items(worker).map(&:event_kind)).to eq([ "w4_change" ])
        expect(unverified_at_commit(worker)).to eq([ "w4_change" ])
      end

      it "records nothing when staff apply the same forms in #{mode} mode" do
        open_gates!(mode: mode)
        review = upload_paper_w9!
        get "/api/v1/admin/w9_reviews/#{review.id}", headers: headers(admin)
        version = response.parsed_body.dig("data", "paper_profile", "version")
        post "/api/v1/admin/w9_reviews/#{review.id}/apply", params: { profile_matches_scan: true, profile_version: version },
          headers: headers(admin), as: :json
        expect(response).to have_http_status(:ok), response.body

        request = signed_w4_request!
        apply_w4!(request, actor: admin, endpoint: "/api/v1/admin/w4_reviews")
        expect(response).to have_http_status(:ok), response.body

        expect(open_items(contractor)).to be_empty
        expect(open_items(worker)).to be_empty
        expect(unverified_at_commit(worker)).to be_empty
      end
    end
  end

  describe "paper W-9 Apply" do
    it "leaves a paper W-9 to staff while the signed form uploads switch is off, since its scan can't be opened" do
      open_gates!
      review = upload_paper_w9!
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_off!(company, EmployeeSignedFormUpload::SWITCH_KEY, actor: admin,
          expected_id: ModuleSwitch.open_activation_id(company, EmployeeSignedFormUpload::SWITCH_KEY), reason: "Synthetic switch-off")
      end

      get "#{w9_endpoint}/#{review.id}", headers: headers(manager)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("data")).to include("can_apply" => false,
        "apply_blocked_reason" => W9ReviewDecision::STAFF_REVIEW_ONLY)
      version = response.parsed_body.dig("data", "paper_profile", "version")
      post "#{w9_endpoint}/#{review.id}/apply", params: { profile_matches_scan: true, profile_version: version },
        headers: headers(manager), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(contractor.reload.w9_on_file).to be(false)
    end

    it "stops a paper Apply whose TIN is already on another contractor, for staff and managers" do
      open_gates!
      other = TenantScope.with_company(company.id) do
        create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
          first_name: "Riley", last_name: "Other", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)
      end
      review = upload_paper_w9!

      apply_paper_w9!(review, actor: manager)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to match(/Riley Other \(record #\d+\) already has this taxpayer ID/)
      get "/api/v1/admin/w9_reviews/#{review.id}", headers: headers(admin)
      version = response.parsed_body.dig("data", "paper_profile", "version")
      post "/api/v1/admin/w9_reviews/#{review.id}/apply", params: { profile_matches_scan: true, profile_version: version },
        headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(contractor.reload.w9_on_file).to be(false)

      TenantScope.with_company(company.id) { other.update!(ssn_encrypted: "899-43-5050") }
      apply_paper_w9!(review, actor: manager)
      expect(response).to have_http_status(:ok), response.body
    end
  end

  describe "test 19: a form without signer evidence stays with staff" do
    it "lets the manager open an e-signed W-4 but not apply it" do
      open_gates!
      request = signed_w4_request!

      get "#{w4_endpoint}/#{request.id}", headers: headers(manager)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data")).to include(
        "can_review" => true, "can_apply" => false, "apply_blocked_reason" => "Cornerstone will review this one."
      )
      starting_on = response.parsed_body.dig("data", "timing", "default_effective_on")
      post "#{w4_endpoint}/#{request.id}/apply", params: { effective_on: starting_on }, headers: headers(manager), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("error")).to eq("Cornerstone will review this one.")
      expect(TenantScope.with_company(company.id) { request.reload.status }).to eq("pending")

      # Staff still apply it.
      apply_w4!(request, actor: admin, endpoint: "/api/v1/admin/w4_reviews")
      expect(response).to have_http_status(:ok), response.body
    end
  end

  describe "test 11: settings, viewers, View As and Sign in as" do
    it "hides and refuses an action whose setting is off" do
      open_gates!(manager_actions: { review_w9: false, full_form_copy: false })

      get w9_endpoint, headers: headers(manager)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "client_manager_setting_off")

      get w4_endpoint, headers: headers(manager)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("permissions")).to include("review_w4" => true, "review_w9" => false, "full_form_copy" => false)

      request = signed_w4_request!
      post "#{w4_endpoint}/#{request.id}/agency_copy", params: { reason: "Agency asked for a copy" }, headers: headers(manager)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "client_manager_setting_off")

      review = upload_paper_w9!
      apply_paper_w9_via_service = -> { W9ReviewDecision.new(review_request: review, actor: manager).apply!(profile_matches_scan: true) }
      TenantScope.with_company(company.id) { expect(&apply_paper_w9_via_service).to raise_error(W9ReviewDecision::AccessDenied) }
    end

    it "refuses viewers, View As and Clerk Sign in as on every action" do
      open_gates!
      review = upload_paper_w9!
      request = signed_w4_request!

      actions = [
        [ :get, w9_endpoint ], [ :get, "#{w9_endpoint}/#{review.id}" ], [ :post, "#{w9_endpoint}/#{review.id}/apply" ],
        [ :post, "#{w9_endpoint}/#{review.id}/invalid" ], [ :get, "#{w9_endpoint}/#{review.id}/masked_copy" ],
        [ :post, "#{w9_endpoint}/#{review.id}/agency_copy" ],
        [ :get, w4_endpoint ], [ :get, "#{w4_endpoint}/#{request.id}" ], [ :post, "#{w4_endpoint}/#{request.id}/apply" ],
        [ :post, "#{w4_endpoint}/#{request.id}/invalid" ], [ :get, "#{w4_endpoint}/#{request.id}/masked_copy" ],
        [ :post, "#{w4_endpoint}/#{request.id}/agency_copy" ]
      ]

      staff = create(:user, role: :super_admin, view_as_allowed: true, company: company, organization: company.organization,
        clerk_id: "clerk_s3_support")
      post "/api/v1/auth/view_as", params: { target_type: "client", target_id: manager.id, reason: "Support check" },
        as: :json, headers: headers(staff, fva: [ 1, 1 ])
      expect(response).to have_http_status(:created).or have_http_status(:ok)
      view_as = headers(staff, fva: [ 1, 1 ]).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))

      sessions = {
        "viewer" => headers(viewer),
        "view as" => view_as,
        "sign in as" => headers(manager, act: { "sub" => "user_staff_impersonator" })
      }
      sessions.each do |label, session_headers|
        actions.each do |verb, path|
          send(verb, path, params: { reason: "Synthetic reason", profile_matches_scan: true }, headers: session_headers)
          expect(response).to have_http_status(:forbidden), "#{label} #{verb.upcase} #{path}: #{response.status}"
        end
      end

      TenantScope.with_company(company.id) do
        expect(review.reload.status).to eq("pending")
        expect(request.reload.status).to eq("pending")
      end
    end

    it "keeps one company's reviews away from another company's manager" do
      open_gates!
      review = upload_paper_w9!
      other = create(:company)
      outsider = create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: other,
        organization: other.organization, clerk_id: "clerk_s3_outsider")

      get w9_endpoint, headers: headers(outsider)
      expect(response).to have_http_status(:forbidden)

      outsider_headers = bearer(outsider.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => other.id.to_s)
      get "#{w9_endpoint}/#{review.id}", headers: outsider_headers
      expect(response).to have_http_status(:not_found)
      post "#{w9_endpoint}/#{review.id}/apply", params: { profile_matches_scan: true }, headers: outsider_headers, as: :json
      expect(response).to have_http_status(:not_found)
      expect(TenantScope.with_company(company.id) { review.reload.status }).to eq("pending")
    end
  end

  describe "own records" do
    it "refuses a manager's own paper W-9 in approval_first mode, matched by email, and lets another manager apply it" do
      open_gates!
      contractor.update_columns(email: manager.email.upcase)
      review = upload_paper_w9!(contractor, actor: second_manager)

      get "#{w9_endpoint}/#{review.id}", headers: headers(manager)
      expect(response.parsed_body.dig("data", "can_apply")).to be(false)
      post "#{w9_endpoint}/#{review.id}/apply", params: { profile_matches_scan: true }, headers: headers(manager), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(TenantScope.with_company(company.id) { review.reload.status }).to eq("pending")

      apply_paper_w9!(review, actor: second_manager)
      expect(response).to have_http_status(:ok), response.body
    end

    it "refuses a manager's own W-4 in approval_first mode, matched by email" do
      open_gates!
      worker.update_columns(email: manager.email)
      request = signed_w4_request!

      TenantScope.with_company(company.id) do
        expect(request.reload.reviewable_by?(manager)).to be(false)
        expect(request.reviewable_by?(second_manager)).to be(true)
      end
    end
  end

  describe "client decisions under the organization lock" do
    it "takes the organization lock FOR SHARE and checks the client portal plan again inside it" do
      open_gates!
      review = upload_paper_w9!
      expect(OrganizationLock).to receive(:lock_all!)
        .with([ company.organization_id ], mode: "FOR SHARE", return_records: false).and_call_original
      allow(PlatformEntitlements).to receive(:require_module!).and_call_original
      allow(PlatformEntitlements).to receive(:require_module!)
        .with(an_instance_of(Company), PlatformEntitlements::CLIENT_PORTAL_MODULE)
        .and_raise(PlatformEntitlements::ModuleNotEntitled.new(module_key: PlatformEntitlements::CLIENT_PORTAL_MODULE))

      TenantScope.with_company(company.id) do
        expect {
          W9ReviewDecision.new(review_request: review, actor: manager).reject!(reason: W9Digital::INVALID_REASONS.keys.first)
        }.to raise_error(PlatformEntitlements::ModuleNotEntitled)
        expect(review.reload.status).to eq("pending")
      end
    end

    it "checks the plan again when a manager decides a W-4" do
      open_gates!
      request = signed_w4_request!
      allow(PlatformEntitlements).to receive(:require_module!).and_call_original
      allow(PlatformEntitlements).to receive(:require_module!)
        .with(an_instance_of(Company), PlatformEntitlements::CLIENT_PORTAL_MODULE)
        .and_raise(PlatformEntitlements::ModuleNotEntitled.new(module_key: PlatformEntitlements::CLIENT_PORTAL_MODULE))

      TenantScope.with_company(company.id) do
        expect { request.reject!(actor: manager, review_notes: nil, invalid_reason: "identity_doubt") }.to raise_error(PlatformEntitlements::ModuleNotEntitled)
        expect(request.reload.status).to eq("pending")
      end
    end
  end

  describe "signed scans" do
    def scan_download_path(review)
      upload_id = TenantScope.with_company(company.id) { review.submission.signed_form_upload_id }
      "/api/v1/client/employees/#{contractor.id}/signed_form_uploads/#{upload_id}/download"
    end

    it "leaves scan downloads as they were while the gate is closed" do
      client_portal!
      form_modules_on!
      review = upload_paper_w9!

      get scan_download_path(review), headers: headers(manager)
      expect(response).to have_http_status(:ok), response.body
    end

    it "treats a scan as a full copy once the gate opens: reason, fresh second factor, audited" do
      open_gates!
      review = upload_paper_w9!

      get scan_download_path(review), headers: headers(manager)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "full_copy_reason_required")

      post scan_download_path(review), params: { reason: "Agency asked for #{W9SpecHelpers::SYNTHETIC_SSN}" }, headers: headers(manager), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "full_copy_reason_invalid")
      expect(response.body).not_to include(W9SpecHelpers::SYNTHETIC_SSN)

      post scan_download_path(review), params: { reason: "Agency asked for a copy" },
        headers: headers(manager, fva: [ 0, -1 ], two_factor_enabled: false), as: :json
      expect(response).to have_http_status(:forbidden)

      post scan_download_path(review), params: { reason: "Agency asked for a copy" },
        headers: headers(manager, act: { "sub" => "user_staff_impersonator" }), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "client_manager_impersonated")

      expect {
        post scan_download_path(review), params: { reason: "Agency asked for a copy" }, headers: headers(manager), as: :json
      }.to change { TenantScope.with_company(company.id) { AuditLog.where(action: "signed_form_upload#download").count } }.by(1)
      expect(response).to have_http_status(:ok), response.body
      audit = TenantScope.with_company(company.id) { AuditLog.where(action: "signed_form_upload#download").last }
      expect(audit).to have_attributes(user_id: manager.id)
      expect(audit.metadata).to include("full_copy_reason" => "Agency asked for a copy", "audience" => "client")
    end

    it "takes the full-copy reason only from a POST body, never a query string" do
      open_gates!
      review = upload_paper_w9!
      downloads = -> { TenantScope.with_company(company.id) { AuditLog.where(action: "signed_form_upload#download").count } }

      expect {
        get scan_download_path(review), params: { reason: "Agency asked for a copy" }, headers: headers(manager)
      }.not_to change(&downloads)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "full_copy_reason_required")

      expect {
        post "#{scan_download_path(review)}?#{{ reason: 'Agency asked for a copy' }.to_query}", headers: headers(manager), as: :json
      }.not_to change(&downloads)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "full_copy_reason_required")

      upload_id = TenantScope.with_company(company.id) { review.submission.signed_form_upload_id }
      post "/api/v1/admin/employees/#{contractor.id}/signed_form_uploads/#{upload_id}/download", headers: headers(admin), as: :json
      expect(response).to have_http_status(:not_found)
    end

    it "shows the paper W-9 scan button only when the scan download would be allowed" do
      w9_show = ->(**opts) {
        get "/api/v1/client/employees/#{contractor.id}/w9", headers: headers(manager, **opts)
        expect(response).to have_http_status(:ok), response.body
        response.parsed_body.dig("data", "can_download_paper")
      }
      client_portal!(manager_actions: { full_form_copy: false })
      form_modules_on!
      review = upload_paper_w9!
      expect(w9_show.call).to be(true) # gate closed: unchanged

      form_requests_on!
      expect(w9_show.call).to be(false)
      get scan_download_path(review), headers: headers(manager)
      expect(response.parsed_body).to include("code" => "client_manager_setting_off")

      TenantScope.with_company(company.id) do
        profile = company.client_operating_profiles.order(:effective_on).last
        options = profile.options.deep_dup
        options["client_portal"]["manager_actions"] = { "full_form_copy" => true }
        profile.update_columns(options: options)
      end
      expect(w9_show.call).to be(true)
      expect(w9_show.call(act: { "sub" => "user_staff_impersonator" })).to be(false)
    end

    it "refuses the scan, and Apply of a paper W-9, when the full-copy setting is off" do
      open_gates!(manager_actions: { full_form_copy: false })
      review = upload_paper_w9!

      get scan_download_path(review), headers: headers(manager)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "client_manager_setting_off")

      get "#{w9_endpoint}/#{review.id}", headers: headers(manager)
      expect(response.parsed_body.fetch("data")).to include("can_download_scan" => false, "can_apply" => false,
        "apply_blocked_reason" => W9ReviewDecision::STAFF_REVIEW_ONLY)

      get "/api/v1/client/employees/#{contractor.id}/signed_form_uploads", params: { form_kind: "w9" }, headers: headers(manager)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("data").map { |upload| upload.fetch("can_download") }).to all(be(false))
    end

    it "refuses the scan if the W-9 is quarantined while the file is being fetched" do
      open_gates!
      review = upload_paper_w9!
      allow_any_instance_of(SignedFormUploadDownloadService).to receive(:fetch_verified_bytes!).and_wrap_original do |original|
        result = original.call
        TenantScope.with_company(company.id) { W9Quarantine.quarantine!(review: review, actor: admin) }
        result
      end

      post scan_download_path(review), params: { reason: "Agency asked for a copy" }, headers: headers(manager), as: :json
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to include("code" => "w9_quarantined")
      expect(AuditLog.where(action: "signed_form_upload#download")).to be_empty
    end

    it "refuses the scan if the full-copy setting turns off while the file is being fetched" do
      open_gates!
      review = upload_paper_w9!
      allow_any_instance_of(SignedFormUploadDownloadService).to receive(:fetch_verified_bytes!).and_wrap_original do |original|
        result = original.call
        TenantScope.with_company(company.id) do
          profile = company.client_operating_profiles.order(:effective_on).last
          options = profile.options.deep_dup
          options["client_portal"]["manager_actions"] = { "full_form_copy" => false }
          profile.update_columns(options: options)
        end
        result
      end

      post scan_download_path(review), params: { reason: "Agency asked for a copy" }, headers: headers(manager), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "client_manager_setting_off")
    end
  end

  describe "client form writes from before slice 3: paper W-9 upload, W-9 invite, paper W-4 entry, W-4 scan upload" do
    let(:paper_w4) do
      { filing_status: "married", w4_form_version: 2026, w4_signed_on: "2026-01-08", received_on: "2026-01-09",
        w4_original_holder: "client_office", w4_original_location: "Synthetic filing room" }
    end

    def view_as_headers(target)
      staff = create(:user, role: :super_admin, view_as_allowed: true, company: company, organization: company.organization,
        clerk_id: "clerk_s3_support_writes")
      post "/api/v1/auth/view_as", params: { target_type: "client", target_id: target.id, reason: "Support check" },
        as: :json, headers: headers(staff, fva: [ 1, 1 ])
      expect(response).to have_http_status(:created).or have_http_status(:ok)
      headers(staff, fva: [ 1, 1 ]).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))
    end

    def form_writes
      {
        "paper W-9 upload" => lambda { |session|
          post "/api/v1/client/employees/#{contractor.id}/w9/paper_upload",
            params: { file: synthetic_pdf_upload, received_on: PayrollBusinessClock.today.iso8601, legibility_confirmed: true },
            headers: session
        },
        "W-9 invite" => lambda { |session|
          post "/api/v1/client/employees/#{contractor.id}/w9/invites",
            params: { recipient_email: contractor.email, email_binding_confirmed: true }, headers: session, as: :json
        },
        "paper W-4 entry" => lambda { |session|
          post "/api/v1/client/employees/#{worker.id}/w4_paper_entry", params: { w4_paper_entry: paper_w4 }, headers: session
        },
        "W-4 scan upload" => lambda { |session|
          post "/api/v1/client/employees/#{worker.id}/signed_form_uploads",
            params: { form_kind: "w4", file: synthetic_pdf_upload(filename: "signed-w4.pdf"), received_on: "2026-01-21",
                      legibility_confirmed: "true", employee_w4_election_id: paper_election.id },
            headers: session
        }
      }
    end

    let(:paper_election) do
      TenantScope.with_company(company.id) do
        worker.employee_w4_elections.create!(company: company, effective_on: Date.new(2026, 2, 1), filing_status: "single",
          w4_form_version: 2026, w4_signed_on: Date.new(2026, 1, 20), received_on: Date.new(2026, 1, 21),
          receipt_method: "paper", source: "paper", reason: "Paper W-4", created_by: admin)
      end
    end

    # A client W-4 scan upload also needs the client view of HR forms, so
    # without it Sign in as would stop at "module off" and prove nothing.
    def client_view_on!(checklists: true)
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_on!(company, "hr.checklists", actor: admin, expected_id: nil) if checklists
        ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: admin, expected_id: nil,
          checks: { "staff_script" => "Synthetic walkthrough passed" })
      end
    end

    before do
      # These writes predate slice 3; the refusal doesn't depend on the gate.
      client_portal!
      form_modules_on!
      create_approved_w9_ceremony!
      allow(W9Notifications::InviteEmail).to receive(:deliver_invite).and_return(:captured)
      paper_election
    end

    it "refuses Clerk Sign in as on every one with the release gate on too" do
      form_requests_on!
      client_view_on!(checklists: false)
      sign_in_as = headers(manager, act: { "sub" => "user_staff_impersonator" })
      form_writes.each do |name, write|
        write.call(sign_in_as)
        expect(response).to have_http_status(:forbidden), "gate on, #{name}: #{response.status} #{response.body}"
        expect(response.parsed_body).to include("code" => "client_manager_impersonated"), "gate on, #{name}"
      end
      TenantScope.with_company(company.id) do
        expect(EmployeeSignedFormUpload.where(company_id: company.id).count).to eq(0)
        expect(EmployeeW9Invite.where(company_id: company.id).count).to eq(0)
      end
    end

    it "refuses View As and Clerk Sign in as on every one, and writes nothing" do
      client_view_on!
      # View As writes stop at the app-wide read-only guard first; Sign in as
      # reaches the action and gets the policy's answer.
      sessions = {
        "view as" => [ view_as_headers(manager), "view_as_read_only" ],
        "sign in as" => [ headers(manager, act: { "sub" => "user_staff_impersonator" }), "client_manager_impersonated" ]
      }
      sessions.each do |label, (session, code)|
        form_writes.each do |name, write|
          write.call(session)
          expect(response).to have_http_status(:forbidden), "#{label} #{name}: #{response.status} #{response.body}"
          expect(response.parsed_body).to include("code" => code), "#{label} #{name}"
        end
      end

      TenantScope.with_company(company.id) do
        expect(EmployeeSignedFormUpload.where(company_id: company.id).count).to eq(0)
        expect(EmployeeW9Invite.where(company_id: company.id).count).to eq(0)
        expect(EmployeeChangeRequest.w4.where(company_id: company.id).count).to eq(0)
      end
    end

    it "still lets a real client manager do each one" do
      client_view_on!
      form_writes.each do |name, write|
        write.call(headers(manager))
        expect(response).to have_http_status(:created), "#{name}: #{response.status} #{response.body}"
      end

      TenantScope.with_company(company.id) do
        expect(EmployeeSignedFormUpload.where(company_id: company.id, form_kind: "w9").count).to eq(1)
        expect(EmployeeSignedFormUpload.where(company_id: company.id, form_kind: "w4").count).to eq(1)
        expect(EmployeeW9Invite.where(company_id: company.id, employee_id: contractor.id).count).to eq(1)
        expect(EmployeeChangeRequest.w4.where(company_id: company.id, employee_id: worker.id).count).to eq(1)
      end
    end
  end

  describe "dashboard attention items" do
    it "counts forms a manager may review only while the gate is open, and never for viewers" do
      client_portal!
      form_modules_on!
      TenantScope.with_company(company.id) do
        CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin)
      end
      upload_paper_w9!
      kinds = lambda do |user|
        get "/api/v1/client/dashboard_summary", params: { fields: "counts" }, headers: headers(user)
        expect(response).to have_http_status(:ok), response.body
        response.parsed_body.dig("data", "attention_items")
      end

      expect(kinds.call(manager)).to eq([])

      form_requests_on!
      expect(kinds.call(manager)).to eq([ { "kind" => "w9_reviews", "count" => 1, "can_act" => true } ])
      expect(kinds.call(viewer)).to eq([])
    end

    it "loads every pending W-9's invite in one query" do
      open_gates!
      second = TenantScope.with_company(company.id) do
        CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin)
        create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
          first_name: "Sam", last_name: "Synthetic", email: "sam@example.test", ssn_encrypted: "899-43-8080", w9_on_file: false)
      end
      esigned_w9!(contractor, name: "Casey Synthetic")
      esigned_w9!(second, name: "Sam Synthetic")

      queries = count_queries_on("employee_w9_invites") do
        get "/api/v1/client/dashboard_summary", params: { fields: "counts" }, headers: headers(manager)
      end
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "attention_items")).to include(a_hash_including("kind" => "w9_reviews", "count" => 2))
      expect(queries).to eq(1)
    end
  end

  describe "full copies" do
    it "needs a reason and the manager's own fresh second factor, and audits the reason" do
      open_gates!
      request = signed_w4_request!

      post "#{w4_endpoint}/#{request.id}/agency_copy", headers: headers(manager)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to eq("Give a reason for opening the full copy.")

      post "#{w4_endpoint}/#{request.id}/agency_copy", params: { reason: "Agency asked for a copy" },
        headers: headers(manager, fva: [ 0, -1 ], two_factor_enabled: false)
      expect(response).to have_http_status(:forbidden)

      post "#{w4_endpoint}/#{request.id}/agency_copy", params: { reason: "Agency asked for 900-43-1010" }, headers: headers(manager)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).not_to include("900-43-1010")

      post "#{w4_endpoint}/#{request.id}/agency_copy", params: { reason: "Agency asked for a copy" }, headers: headers(manager)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      audit = TenantScope.with_company(company.id) { AuditLog.where(action: "employee_w4#agency_copy").last }
      expect(audit).to have_attributes(user_id: manager.id)
      expect(audit.metadata).to include("reason" => "Agency asked for a copy")
    end

    it "covers the client W-9 full copy: reason, fresh second factor, setting, Sign in as, audit" do
      open_gates!
      review = TenantScope.with_company(company.id) do
        ceremony = W9CeremonyVersion.where(status: "approved").first || create_approved_w9_ceremony!
        invite = W9InviteService.create!(company: company, employee: contractor, actor: admin,
          recipient_email: contractor.email, email_binding_confirmed: true).invite
        verified = verify_w9_code!(invite, send_w9_code!(invite))
        args = {
          company: company, employee: contractor, entries: synthetic_w9_entries("line1_name" => "Casey Synthetic"),
          ceremony_version_id: ceremony.id, invite: verified.invite, auth_method: "invite_email_otp",
          session_ref_sha256: verified.invite.otp_session_digest, ip_address: "127.0.0.1", user_agent: "RSpec"
        }
        preview = W9SigningService.new(**args).preview!
        W9SigningService.new(**args, payload_sha256: preview.fetch(:payload_sha256), preview_token: preview.fetch(:preview_token),
          typed_name: "Casey Synthetic").call!.review_request
      end
      path = "#{w9_endpoint}/#{review.id}/agency_copy"

      post path, headers: headers(manager)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to eq("Give a reason for opening the full copy.")

      post path, params: { reason: "Agency asked for #{W9SpecHelpers::SYNTHETIC_SSN}" }, headers: headers(manager)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).not_to include(W9SpecHelpers::SYNTHETIC_SSN)

      post path, params: { reason: "Agency asked for a copy" }, headers: headers(manager, fva: [ 0, -1 ], two_factor_enabled: false)
      expect(response).to have_http_status(:forbidden)

      post path, params: { reason: "Agency asked for a copy" }, headers: headers(manager, act: { "sub" => "user_staff_impersonator" })
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "client_manager_impersonated")

      post path, params: { reason: "Agency asked for a copy" }, headers: headers(manager)
      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(response.media_type).to eq("application/pdf")
      audit = TenantScope.with_company(company.id) { AuditLog.where(user_id: manager.id).where("action LIKE ?", "%agency_copy%").last }
      expect(audit).to be_present
      expect(audit.metadata.to_json).to include("Agency asked for a copy")

      TenantScope.with_company(company.id) do
        profile = company.client_operating_profiles.order(:effective_on).last
        options = profile.options.deep_dup
        options["client_portal"]["manager_actions"] = { "full_form_copy" => false }
        profile.update_columns(options: options)
      end
      post path, params: { reason: "Agency asked for a copy" }, headers: headers(manager)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "client_manager_setting_off")
    end

    it "validates a staff full-copy reason too when one is given" do
      open_gates!
      request = signed_w4_request!
      staff_headers = headers(admin)

      post "/api/v1/admin/w4_reviews/#{request.id}/agency_copy", params: { reason: "Agency asked for 900-43-1010" },
        headers: staff_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).not_to include("900-43-1010")

      post "/api/v1/admin/w4_reviews/#{request.id}/agency_copy", params: { reason: "x" * 501 }, headers: staff_headers
      expect(response).to have_http_status(:unprocessable_content)

      post "/api/v1/admin/w4_reviews/#{request.id}/agency_copy", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
    end

    it "lets another manager open the review list only while the review setting is on" do
      open_gates!
      signed_w4_request!
      get w4_endpoint, headers: headers(second_manager)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data").length).to eq(1)
    end
  end
end
