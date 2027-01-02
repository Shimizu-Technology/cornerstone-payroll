# frozen_string_literal: true

require "rails_helper"

# Piece 3b: the employee app knows a W-9 is waiting, and the tax number gets
# its own step. Real Clerk token verification and the RLS guard; every name
# and number here is fictional.
RSpec.describe "W-9 in the employee app", type: :request do
  include W9SpecHelpers
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Coral Kitchen") }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization, clerk_id: "clerk_w9app_admin") }
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      first_name: "Elliot", last_name: "Fictional", email: "elliot@example.test",
      ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
  end
  let(:portal_user) { create(:user, role: :portal_employee, company: company, organization: company.organization, clerk_id: "clerk_w9app_elliot") }
  let!(:link) { EmployeeAccountLink.create!(company: company, employee: contractor, user: portal_user, status: "active") }
  let(:headers) { bearer(portal_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Employee-Link-Id" => link.id.to_s) }

  before do
    stub_w9_fingerprint_key!
    portal_on!(company)
  end

  def portal_on!(target, tax_forms: true)
    TenantScope.with_company(target.id) do
      target.client_operating_profiles.create!(
        # Before the fixed Dec 29 below, so the app is on whatever day the specs run.
        effective_on: Date.new(2026, 12, 1), version: 1, offering: "payroll_service", hours_source: "manual",
        employee_portal_enabled: true,
        options: { "subdomain_enabled" => false, "employee_portal" => { "features" => { "tax_forms" => tax_forms } } }
      )
      activate_employee_app!(target)
    end
  end

  def online_on!(target = company, actor = admin)
    create_approved_w9_ceremony! unless W9CeremonyVersion.where(status: "approved").exists?
    TenantScope.with_company(target.id) { enable_w9_digital!(target, actor) }
  end

  def online_off!(target = company, actor = admin)
    TenantScope.with_company(target.id) do
      open = CompanyModuleSwitch.where(company: target, key: W9Digital::KEY).order(id: :desc).first
      ModuleSwitch.turn_off!(target, W9Digital::KEY, actor: actor, expected_id: open.id, reason: "Synthetic spec") if open&.open?
    end
  end

  def open_request!(employee, at: Time.zone.parse("2026-12-28 09:15:00 +10:00"))
    TenantScope.with_company(employee.company_id) do
      OnboardingFormRequest.create!(company_id: employee.company_id, employee: employee, form_kind: "w9", channel: "w9_link",
        requested_by: admin, requested_at: at, request_key: SecureRandom.uuid)
    end
  end

  # Signs in the app, as the contractor would, and returns the receipt.
  def sign_in_app!(entries = synthetic_w9_entries("line1_name" => "Elliot Fictional"))
    post "/api/v1/employee/w9/preview", params: { w9: entries }, headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    preview = response.parsed_body.fetch("data")
    post "/api/v1/employee/w9/sign", headers: headers, as: :json, params: {
      w9: entries, payload_sha256: preview.fetch("payload_sha256"), preview_token: preview.fetch("preview_token"),
      typed_name: "Elliot Fictional", ceremony_version_id: preview.dig("ceremony", "id")
    }
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.fetch("data")
  end

  def context_for(request_headers = headers)
    get "/api/v1/employee/context", headers: request_headers
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  # Rows that opening the app could write if it called the W-9 form to check.
  def w9_rows
    [ W9CeremonyVersion.count, EmployeeW9Submission.count, EmployeeW9ReviewRequest.count, OnboardingFormRequest.count,
      EmployeeAccountLink.where.not(w9_signing_preview: nil).count, AuditLog.where("action LIKE 'employee_w9%'").count ]
  end

  describe "the context response, Home and Tax forms" do
    # Open request x signing online x worker type x already signed.
    cases = [ true, false ].product([ true, false ], %w[1099 w2], [ true, false ])

    cases.each do |open, online, worker_type, signed|
      it "with#{'out' unless open} an open request, signing online #{online ? 'on' : 'off'}, a #{worker_type} worker, #{signed ? 'already signed' : 'not signed'}" do
        travel_to Time.zone.parse("2026-12-29 10:00:00 +10:00") do
          if signed
            online_on!
            sign_in_app!
          end
          open_request!(contractor) if open
          online ? online_on! : online_off!
          contractor.update_columns(employment_type: "w2", contractor_type: nil) if worker_type == "w2"

          before_rows = w9_rows
          body = context_for
          get "/api/v1/employee/tax_forms", headers: headers
          expect(w9_rows).to eq(before_rows)

          expect(body.fetch("worker_type")).to eq(worker_type)
          if worker_type == "w2"
            expect(body).not_to have_key("w9_request")
          elsif signed
            expect(body.fetch("w9_request")).to eq("state" => "signed", "signed_on" => "2026-12-29", "can_sign_online" => false)
          elsif open
            expect(body.fetch("w9_request")).to eq("state" => "open", "requested_on" => "2026-12-28", "can_sign_online" => online)
          else
            expect(body).not_to have_key("w9_request")
          end
          expect(body.to_json).not_to include("899-43", "899431010", "admin", admin.email)
        end
      end
    end

    it "counts a W-9 link that reached them as waiting, and one that bounced as not" do
      online_on!
      invite = TenantScope.with_company(company.id) do
        W9InviteService.create!(company: company, employee: contractor, actor: admin, recipient_email: contractor.email,
          email_binding_confirmed: true).invite
      end
      invite.update_columns(delivery_status: "sent", created_at: Time.zone.parse("2026-12-20 08:00:00 +10:00"))
      expect(context_for.fetch("w9_request")).to include("state" => "open", "requested_on" => "2026-12-20", "can_sign_online" => true)

      invite.update_columns(delivery_status: "bounced")
      expect(context_for).not_to have_key("w9_request")
    end

    it "offers the paper form when the signing wording isn't approved for a real company" do
      TenantScope.with_company(company.id) { enable_w9_digital!(company, admin) }
      open_request!(contractor)
      expect(W9CeremonyVersion.count).to eq(0)
      expect(context_for.fetch("w9_request")).to include("state" => "open", "can_sign_online" => false)

      # A draft version exists (someone opened a form elsewhere): still blocked for a real company.
      W9CeremonyVersion.ensure_draft!
      expect(context_for.fetch("w9_request")).to include("can_sign_online" => false)
      expect(W9CeremonyVersion.count).to eq(1)
    end

    it "keeps the button off when the company doesn't post tax forms in the app" do
      online_on!
      open_request!(contractor)
      TenantScope.with_company(company.id) do
        company.client_operating_profiles.order(:version).last
          .update!(options: { "subdomain_enabled" => false, "employee_portal" => { "features" => { "tax_forms" => false } } })
      end
      expect(context_for.fetch("w9_request")).to include("state" => "open", "can_sign_online" => false)
    end
  end

  describe "who sees it" do
    before do
      online_on!
      open_request!(contractor)
    end

    it "never shows another person's request, or a request in another company" do
      coworker = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
        first_name: "Noa", last_name: "Fictional", email: "noa@example.test")
      coworker_user = create(:user, role: :portal_employee, company: company, organization: company.organization, clerk_id: "clerk_w9app_noa")
      coworker_link = EmployeeAccountLink.create!(company: company, employee: coworker, user: coworker_user, status: "active")
      coworker_headers = bearer(coworker_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Employee-Link-Id" => coworker_link.id.to_s)
      expect(context_for(coworker_headers)).not_to have_key("w9_request")

      # The same person also contracts for another company, with nothing asked there.
      other = create(:company, name: "Harbor Finch Kitchen")
      portal_on!(other)
      other_admin = create(:user, role: :org_admin, company: other, organization: other.organization, clerk_id: "clerk_w9app_other_admin")
      TenantScope.with_company(other.id) { enable_w9_digital!(other, other_admin) }
      other_record = create(:employee, company: other, employment_type: "contractor", contractor_type: "individual",
        first_name: "Elliot", last_name: "Fictional", email: "elliot@example.test")
      other_link = EmployeeAccountLink.create!(company: other, employee: other_record, user: portal_user, status: "active")
      other_headers = bearer(portal_user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Employee-Link-Id" => other_link.id.to_s)
      expect(context_for(other_headers)).not_to have_key("w9_request")
      # And their own request stays theirs.
      expect(context_for.fetch("w9_request")).to include("state" => "open")
    end

    it "is never shown to a signed-out session" do
      get "/api/v1/employee/context", headers: { "X-Employee-Link-Id" => link.id.to_s }
      expect(response.status).to be_in([ 401, 404 ])
      expect(response.body).not_to include("w9_request", "Coral Kitchen")
    end

    context "in a view-only support session" do
      let(:company) { create(:company, name: "Coral Kitchen", subdomain_slug: "example-w9app") }
      let!(:staff) { create(:user, company: company, role: :super_admin, view_as_allowed: true, clerk_id: "user_w9app_support") }

      around do |example|
        saved = ENV["REQUIRE_MFA"]
        ENV["REQUIRE_MFA"] = "true"
        example.run
      ensure
        ENV["REQUIRE_MFA"] = saved
      end

      it "leaves the W-9 out, and can't check a number" do
        TenantScope.with_company(company.id) do
          company.client_operating_profiles.order(:version).last.update!(options: { subdomain_enabled: true,
            "employee_portal" => { "features" => { "tax_forms" => true } } })
        end
        staff_headers = bearer("user_w9app_support", fva: [ 1, 1 ], two_factor_enabled: true)
        post "/api/v1/auth/view_as", params: { target_type: "employee", target_id: contractor.id, reason: "Check a display question" },
          as: :json, headers: staff_headers.merge("X-Company-Id" => company.id.to_s)
        expect(response).to have_http_status(:created), response.body
        view_as = bearer("user_w9app_support", azp: "https://example-w9app.shimizu-technology.com", fva: [ 1, 1 ], two_factor_enabled: true)
          .merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))

        body = context_for(view_as)
        expect(body.fetch("worker_type")).to eq("1099")
        expect(body).not_to have_key("w9_request")

        post "/api/v1/employee/w9/check_tin", params: { w9: { tin_type: "ssn", tin: "899-43-1010",
          line3a_tax_classification: "individual_sole_proprietor" } }, headers: view_as, as: :json
        expect(response.status).to be_in([ 403, 404 ])
        expect(response.body).not_to include("899")
      end
    end
  end

  describe "POST /api/v1/employee/w9/check_tin" do
    before { online_on! }

    def check(tin_type, tin, classification = "individual_sole_proprietor")
      post "/api/v1/employee/w9/check_tin", headers: headers, as: :json,
        params: { w9: { tin_type: tin_type, tin: tin, line3a_tax_classification: classification } }
    end

    # A check writes nothing at all: not even an audit row.
    def every_row
      w9_rows + [ AuditLog.count, TaxAuditLog.count ]
    end

    # One number for every rule W9PayloadBuilder has for the number (W9TinCheck::REASONS).
    rules = {
      "w9_classification_missing" => [ "ssn", "899-43-1010", "" ],
      "w9_tin_type_missing" => [ "", "899-43-1010" ],
      "w9_tin_type_not_for_business" => [ "ssn", "899-43-1010", "c_corporation" ],
      "w9_applied_for_with_number" => [ "applied_for", "899-43-1010" ],
      "w9_tin_blank" => [ "ssn", "" ],
      "w9_not_nine_digits" => [ "ssn", "899-43-101" ],
      "w9_ssn_area_zero" => [ "ssn", "000-43-1010" ],
      "w9_ssn_area_666" => [ "ssn", "666-43-1010" ],
      "w9_ssn_area_nine" => [ "ssn", "900-43-1010" ],
      "w9_ssn_group_zero" => [ "ssn", "899-00-1010" ],
      "w9_ssn_serial_zero" => [ "ssn", "899-43-0000" ],
      "w9_itin_first_digit" => [ "itin", "899-70-3030" ],
      "w9_itin_group" => [ "itin", "900-43-3030" ],
      "w9_itin_serial_zero" => [ "itin", "900-70-0000" ],
      "w9_ein_prefix_zero" => [ "ein", "00-1234567" ],
      "w9_ein_suffix_zero" => [ "ein", "99-0000000" ]
    }

    it "has a case for every reason" do
      # ssn_looks_like_itin is reachable only in a demo company (spec/services/w9_tin_check_spec.rb).
      expect(rules.keys + [ "w9_ssn_looks_like_itin" ]).to match_array(W9TinCheck::REASONS.keys.map { |key| "w9_#{key}" })
    end

    rules.each do |code, (tin_type, tin, classification)|
      it "gives the plain reason for #{code}, and never the number" do
        expect { check(tin_type, tin, classification || "individual_sole_proprietor") }.not_to change { every_row }
        expect(response).to have_http_status(:unprocessable_entity)
        reason = W9TinCheck::REASONS.fetch(code.delete_prefix("w9_"))
        expect(response.parsed_body).to include("code" => code, "error" => reason)
        digits = tin.delete("-")
        expect(response.body).not_to include(tin) if tin.present?
        expect(response.body).not_to include(digits) if digits.present?
        expect(response.headers["Cache-Control"]).to include("no-store")
      end
    end

    it "accepts a good number of each kind, and Applied For with no number, writing nothing" do
      expect do
        check("ssn", "899-43-1010")
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to eq("data" => { "ok" => true })
        check("itin", "900703030")
        expect(response).to have_http_status(:ok)
        check("ein", "99-1234567", "llc")
        expect(response).to have_http_status(:ok)
        check("applied_for", "", "partnership")
        expect(response).to have_http_status(:ok)
      end.not_to change { every_row }
    end

    it "starts the form with the signed-in contractor's own full name, and nobody else's" do
      contractor.update!(middle_name: "Quill")
      get "/api/v1/employee/w9", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "name_on_record")).to eq(contractor.reload.legal_name)
      expect(response.parsed_body.dig("data", "name_on_record")).to include("Elliot", "Fictional")

      # Another company's contractor, signed in as themselves, can't read it through this link.
      other_company = create(:company, name: "Reef Design")
      stranger = create(:user, role: :portal_employee, company: other_company, organization: other_company.organization, clerk_id: "clerk_w9app_stranger")
      get "/api/v1/employee/w9", headers: bearer(stranger.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Employee-Link-Id" => link.id.to_s)
      expect(response).to have_http_status(:not_found).or have_http_status(:forbidden)
      expect(response.body).not_to include("Fictional")

      # A client login is no employee.
      viewer = create(:user, role: :client, client_access_level: "viewer", company: company, organization: company.organization, clerk_id: "clerk_w9app_viewer")
      get "/api/v1/employee/w9", headers: bearer(viewer.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s)
      expect(response).not_to have_http_status(:ok)
      expect(response.body).not_to include("Fictional")
    end

    it "is refused, like preview and sign, for someone no longer working there or whose W-9 intake closed" do
      contractor.update_columns(status: "terminated")
      expect { check("ssn", "899-43-1010") }.not_to change { every_row }
      expect(response).to have_http_status(:not_found)

      # A W-9 intake contractor (employees_w9_intake_pending_check): checks while intake is open, refused once it closes.
      contractor.update_columns(status: "inactive", pay_rate: 0, portal_pending_approval: false, readiness_gate_enforced: false,
        intake_exception: {}, w9_intake_pending: true, w9_intake_closed_at: nil)
      check("ssn", "899-43-1010")
      expect(response).to have_http_status(:ok)
      contractor.update_columns(w9_intake_closed_at: Time.current)
      expect { check("ssn", "899-43-1010") }.not_to change { every_row }
      expect(response).to have_http_status(:not_found)
      post "/api/v1/employee/w9/preview", params: { w9: synthetic_w9_entries }, headers: headers, as: :json
      expect(response).to have_http_status(:not_found)
    end

    it "is closed when signing online isn't on, and to someone who isn't a contractor" do
      online_off!
      check("ssn", "899-43-1010")
      expect(response).to have_http_status(:not_found)

      online_on!
      contractor.update_columns(employment_type: "w2", contractor_type: nil)
      check("ssn", "899-43-1010")
      expect(response).to have_http_status(:not_found)
    end

    it "still checks the number again on the last step, with the same plain reason" do
      entries = synthetic_w9_entries("line1_name" => "Elliot Fictional", "tin" => "899-00-1010")
      expect do
        post "/api/v1/employee/w9/preview", params: { w9: entries }, headers: headers, as: :json
      end.not_to change { EmployeeAccountLink.where.not(w9_signing_preview: nil).count }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "w9_ssn_group_zero", "error" => W9TinCheck::REASONS.fetch("ssn_group_zero"),
        "details" => { "tin" => [ W9TinCheck::REASONS.fetch("ssn_group_zero") ] })
      expect(response.body).not_to include("899-00-1010", "899001010")

      # Sign with a number that changed since its review is refused too.
      good = synthetic_w9_entries("line1_name" => "Elliot Fictional")
      post "/api/v1/employee/w9/preview", params: { w9: good }, headers: headers, as: :json
      preview = response.parsed_body.fetch("data")
      post "/api/v1/employee/w9/sign", headers: headers, as: :json, params: {
        w9: entries, payload_sha256: preview.fetch("payload_sha256"), preview_token: preview.fetch("preview_token"),
        typed_name: "Elliot Fictional", ceremony_version_id: preview.dig("ceremony", "id")
      }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "w9_ssn_group_zero")
      expect(EmployeeW9Submission.count).to eq(0)
    end
  end

  describe "the receipt email on signing" do
    before { online_on! }

    it "says it was emailed only when the email went out" do
      allow(W9Notifications::InviteEmail).to receive(:deliver_receipt).and_return(:sent)
      expect(sign_in_app!).to include("receipt_emailed" => true)
    end

    %i[skipped captured failed].each do |status|
      it "says it wasn't emailed when delivery was #{status}" do
        allow(W9Notifications::InviteEmail).to receive(:deliver_receipt).and_return(status)
        expect(sign_in_app!).to include("receipt_emailed" => false)
      end
    end

    it "counts mail a test copy of the app kept for itself as not emailed" do
      allow(W9Notifications::InviteEmail).to receive(:delivery_ready?).and_return(true)
      allow(DemoOutbound).to receive(:scoped).and_yield
      allow(PortalNotifications::Transport).to receive(:deliver).and_return({ "id" => "local-1", "local_captured" => true })
      expect(sign_in_app!).to include("receipt_emailed" => false)
    end
  end
end
