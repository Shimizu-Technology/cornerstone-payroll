# frozen_string_literal: true

require "rails_helper"

# Onboarding slice 2 endpoints (spec v5 §3.1, §4, §8.2–§8.4, §10.2; acceptance
# tests 11, 14, 16 and 20). Fictional people and numbers only.
RSpec.describe "Onboarding slice 2 endpoints", type: :request do
  include W9SpecHelpers
  include EmployeeLinkHelpers
  include EmployeeLifecyclePr4Helpers
  include OnboardingSlice2Helpers

  let(:company) { create(:company) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization, clerk_id: "clerk_s2_admin") }
  let(:accountant) do
    create(:user, role: :accountant, company: company, organization: company.organization, clerk_id: "clerk_s2_accountant")
  end
  let(:manager) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "manager", company: company,
      organization: company.organization, clerk_id: "clerk_s2_manager", name: "Manager One")
  end
  let(:viewer) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "viewer", company: company,
      organization: company.organization, clerk_id: "clerk_s2_viewer")
  end
  let(:intake_params) do
    { first_name: "Riley", last_name: "Fictional", email: "riley.fictional@example.test", contractor_type: "individual" }
  end

  before { stub_w9_fingerprint_key! }

  def headers(user)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def signed_review_for(employee, actor)
    in_company do
      create_approved_w9_ceremony!
      slice2_sign_via_invite!(company, employee, actor).review_request
    end
  end

  describe "with hr.form_requests off (test 20)" do
    before do
      slice2_client_portal!(company)
      slice2_w9_digital_on!(company, admin)
    end

    it "answers 404 module_switched_off to staff and managers, and leaves existing responses unchanged" do
      post "/api/v1/admin/w9_intake_contractors", params: intake_params, headers: headers(admin), as: :json
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
      post "/api/v1/client/w9_intake_contractors", params: intake_params, headers: headers(manager), as: :json
      expect(response).to have_http_status(:not_found)
      # Asked on every Employees page load, so it answers "not available"
      # instead of a failing 404.
      [ [ "admin", admin ], [ "client", manager ] ].each do |namespace, actor|
        get "/api/v1/#{namespace}/onboarding_permissions", headers: headers(actor)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["available"]).to be(false)
        expect(response.parsed_body["data"].values).to all(be(false))
      end
      get "/api/v1/client/employees/#{create(:employee, company: company).id}/w9_intake", headers: headers(manager)
      expect(response).to have_http_status(:not_found)

      contractor = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
        email: "casey@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)
      get "/api/v1/admin/employees/#{contractor.id}/w9", headers: headers(admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["data"]).not_to have_key("onboarding")
      get "/api/v1/admin/employees/#{contractor.id}", headers: headers(admin)
      expect(response.parsed_body.to_json).not_to include("w9_intake")
      review = signed_review_for(contractor, admin)
      get "/api/v1/admin/w9_reviews/#{review.id}", headers: headers(admin)
      expect(response.parsed_body.dig("data", "can_quarantine")).to be(false)
    end

    # The gate-off 200 skips only the gate check. A caller from another company
    # is still refused before it, and an accountant (who has payroll operations,
    # so is let in) learns only that nothing is available.
    it "still refuses onboarding_permissions to a caller from another company and shows an accountant nothing" do
      other_company = create(:company)
      outsider = create(:user, role: :org_admin, company: other_company, organization: other_company.organization,
        clerk_id: "clerk_s2_outsider")
      other_manager = create(:user, :with_client_assignment, role: :client, client_access_level: "manager",
        company: other_company, organization: other_company.organization, clerk_id: "clerk_s2_other_manager")
      [ [ "admin", outsider ], [ "client", other_manager ] ].each do |namespace, actor|
        get "/api/v1/#{namespace}/onboarding_permissions", headers: headers(actor)
        expect(response).to have_http_status(:forbidden), namespace
        expect(response.parsed_body).to include("code" => "company_context_unavailable")
        expect(response.parsed_body).not_to have_key("available")
        expect(response.parsed_body).not_to have_key("data")
      end

      get "/api/v1/admin/onboarding_permissions", headers: headers(accountant)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["available"]).to be(false)
      expect(response.parsed_body["data"].values).to all(be(false))
    end
  end

  describe "with the gates on" do
    before { slice2_gates_on!(company, admin) }

    it "lets a manager add a pre-engagement contractor and hides it from the default directory" do
      post "/api/v1/client/w9_intake_contractors", params: intake_params, headers: headers(manager), as: :json
      expect(response).to have_http_status(:created), response.body
      id = response.parsed_body.dig("data", "id")
      expect(response.parsed_body["data"]).to include("w9_intake_pending" => true, "status" => "inactive")

      get "/api/v1/client/employees", headers: headers(manager)
      expect(response.parsed_body["data"].map { |row| row["id"] }).not_to include(id)
      get "/api/v1/client/employees", params: { w9_intake: "only" }, headers: headers(manager)
      expect(response.parsed_body["data"].map { |row| row["id"] }).to eq([ id ])

      get "/api/v1/client/onboarding_permissions", headers: headers(manager)
      expect(response.parsed_body.dig("data", "add_contractor")).to be(true)
      expect(response.parsed_body["available"]).to be(true)
    end

    it "refuses a viewer with 403 and a staff role without payroll operations (test 11)" do
      post "/api/v1/client/w9_intake_contractors", params: intake_params, headers: headers(viewer), as: :json
      expect(response).to have_http_status(:forbidden)

      employee = slice2_intake!(company, admin)
      post "/api/v1/admin/employees/#{employee.id}/w9_intake/engage",
        params: slice2_engage_attrs(tin: "900-55-2222", tin_type: "ssn", override_reason: "Paper W-9"), headers: headers(accountant), as: :json
      expect(response).to have_http_status(:forbidden)
    end

    it "refuses status, pay and type edits on an intake row with a clean 422" do
      employee = slice2_intake!(company, admin)
      patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { pay_rate: 900 } }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("engage_first")

      pay = {
        compensation_wage_rate_edits: [ { label: "Regular", rate: 25, is_primary: true } ],
        wage_rates: [ { label: "Regular", rate: 25, is_primary: true } ],
        compensation_historical_correction: true, compensation_change_reason: "Raise",
        compensation_effective_on: PayrollBusinessClock.today.iso8601
      }
      pay.each do |field, value|
        patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { phone: "671-555-0100", field => value } },
          headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity), field.to_s
        expect(response.parsed_body).to include("code" => "engage_first", "details" => { field.to_s => [ "Engage this contractor first" ] })
      end
      expect(in_company { employee.reload.employee_compensation_changes.count }).to eq(1)
      expect(employee.phone).to be_nil

      patch "/api/v1/client/employees/#{employee.id}", params: { employee: { employment_type: "hourly" } },
        headers: headers(manager), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("engage_first")

      patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { phone: "671-555-0100" } }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:ok)
    end

    it "keeps an existing employee's create and update flows unchanged" do
      worker = create(:employee, company: company)
      patch "/api/v1/admin/employees/#{worker.id}", params: { employee: { pay_rate: 31.5, compensation_revision: in_company { EmployeeCompensationChangeService.revision(worker.reload) } } }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(worker.reload.pay_rate).to eq(31.5)
    end

    it "engages from the API and shows a manager's Engage as an unverified new hire in client-managed mode (test 14)" do
      unlock_lifecycle_mode!
      ClientOperatingProfile.where(company_id: company.id).delete_all
      create_client_managed_profile!(company, options: { "client_portal" => { "employee_lifecycle_mode" => "client_managed" } })
      employee = slice2_intake!(company, manager)
      post "/api/v1/client/employees/#{employee.id}/w9_intake/engage",
        params: slice2_engage_attrs(tin: "900-55-3333", tin_type: "ssn", override_reason: "Signed paper W-9 on site",
          address_line1: "1 Fictional Way", city: "Hagatna", state: "GU", zip: "96910"),
        headers: headers(manager), as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "status")).to eq("active")
      in_company do
        expect(EmployeeVerificationItem.where(employee_id: employee.id).pluck(:event_kind)).to include("new_hire")
      end
    end

    it "refuses Engage for a manager when engage_contractor is off (test 11)" do
      ClientOperatingProfile.where(company_id: company.id).delete_all
      slice2_client_portal!(company, manager_actions: { engage_contractor: false })
      employee = slice2_intake!(company, admin)
      post "/api/v1/client/employees/#{employee.id}/w9_intake/engage",
        params: slice2_engage_attrs(tin: "900-55-4444", tin_type: "ssn", override_reason: "Paper W-9"), headers: headers(manager), as: :json
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/client/onboarding_permissions", headers: headers(manager)
      expect(response.parsed_body.dig("data", "engage")).to be(false)
    end

    it "engages with digital W-9 off: the directory, the contractor's state and Engage need only form requests" do
      employee = slice2_intake!(company, manager)
      in_company do
        %w[hr.signed_form_uploads hr.w9_digital].each do |key|
          switch = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: key)
          ModuleSwitch.turn_off!(company, key, actor: admin, expected_id: switch.id, reason: "Paper only")
        end
      end
      get "/api/v1/client/employees/#{employee.id}/w9", headers: headers(manager)
      expect(response).to have_http_status(:not_found)

      [ [ "admin", admin ], [ "client", manager ] ].each do |namespace, actor|
        get "/api/v1/#{namespace}/onboarding_permissions", headers: headers(actor)
        expect(response.parsed_body["data"]).to include("add_contractor" => true, "engage" => true)
        get "/api/v1/#{namespace}/employees/#{employee.id}", headers: headers(actor)
        expect(response.parsed_body.dig("data", "w9_intake_pending")).to be(true)
        get "/api/v1/#{namespace}/employees/#{employee.id}/w9_intake", headers: headers(actor)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["data"]).to include("open_request" => nil, "quarantined_at" => nil,
          "w9_intake" => { "pending" => true, "closed_at" => nil, "w9_applied" => false })
        expect(response.parsed_body.dig("data", "permissions", "engage")).to be(true)
      end
      get "/api/v1/client/employees/#{employee.id}/w9_intake", headers: headers(viewer)
      expect(response.parsed_body.dig("data", "permissions").values).to all(be(false))

      post "/api/v1/client/employees/#{employee.id}/w9_intake/engage",
        params: slice2_engage_attrs(tin: "900-55-3333", tin_type: "ssn", override_reason: "Signed paper W-9 on site",
          address_line1: "1 Fictional Way", city: "Hagatna", state: "GU", zip: "96910"),
        headers: headers(manager), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "status")).to eq("active")
    end

    it "refuses a paper W-9 once intake is closed" do
      employee = slice2_intake!(company, manager)
      in_company { W9IntakeContractors::Close.call!(company: company, actor: manager, employee: employee) }
      get "/api/v1/client/employees/#{employee.id}/w9", headers: headers(manager)
      expect(response.parsed_body.dig("data", "can_upload_paper")).to be(false)

      expect_any_instance_of(R2StorageService).not_to receive(:upload_immutable_private)
      post "/api/v1/client/employees/#{employee.id}/w9/paper_upload",
        params: { file: synthetic_pdf_upload, received_on: PayrollBusinessClock.today.iso8601, legibility_confirmed: true },
        headers: headers(manager)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("w9_intake_closed")
      expect(in_company { EmployeeSignedFormUpload.where(employee_id: employee.id).count }).to eq(0)
    end

    it "lists and cancels the open W-9 request" do
      employee = slice2_intake!(company, manager)
      in_company do
        create_approved_w9_ceremony!
        W9InviteService.create!(company: company, employee: employee, actor: manager,
          recipient_email: employee.email, email_binding_confirmed: true)
      end
      get "/api/v1/client/employees/#{employee.id}/onboarding_form_requests", headers: headers(manager)
      rows = response.parsed_body["data"]
      expect(rows.map { |row| row["status"] }).to eq([ "open" ])

      post "/api/v1/client/onboarding_form_requests/#{rows.first["id"]}/cancel", headers: headers(manager), as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "status")).to eq("cancelled")
    end

    it "answers 403 when the portal plan is removed mid-request, and 409 when the company moved organization" do
      employee = slice2_intake!(company, admin)
      path = "/api/v1/client/employees/#{employee.id}/w9_intake/close"
      allow(OnboardingFormAccess).to receive(:lock_company!).and_wrap_original do |original, *args|
        allow(PlatformEntitlements).to receive(:require_module!)
          .and_raise(PlatformEntitlements::ModuleNotEntitled.new(module_key: PlatformEntitlements::CLIENT_PORTAL_MODULE))
        original.call(*args)
      end
      post path, headers: headers(manager), as: :json
      expect(response).to have_http_status(:forbidden)

      allow(PlatformEntitlements).to receive(:require_module!).and_call_original
      allow(OnboardingFormAccess).to receive(:lock_company!).and_raise(ModuleSwitch::OrganizationChanged)
      post path, headers: headers(manager), as: :json
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("organization_changed")
      expect(employee.reload.w9_intake_closed_at).to be_nil
    end

    it "keeps another company's rows out of reach" do
      other = create(:company, organization: company.organization)
      other_employee = create(:employee, company: other)
      post "/api/v1/client/employees/#{other_employee.id}/w9_intake/close", headers: headers(manager), as: :json
      expect(response).to have_http_status(:not_found)
    end

    describe "quarantine (test 16)" do
      let(:contractor) do
        create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
          first_name: "Casey", last_name: "Synthetic", email: "casey@example.test",
          ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
      end

      it "closes the W-9 to everyone until staff open the incident with a reason" do
        review = signed_review_for(contractor, admin)
        get "/api/v1/client/w9_reviews/#{review.id}", headers: headers(manager)
        expect(response.parsed_body.dig("data", "can_quarantine")).to be(true)

        post "/api/v1/client/w9_reviews/#{review.id}/quarantine", headers: headers(manager), as: :json
        expect(response).to have_http_status(:ok)
        expect(review.reload).to have_attributes(status: "quarantined", review_reason_code: "misdirected_recipient")

        [
          [ :get, "/api/v1/client/w9_reviews/#{review.id}", manager ],
          [ :get, "/api/v1/client/w9_reviews/#{review.id}/masked_copy", manager ],
          [ :post, "/api/v1/client/w9_reviews/#{review.id}/apply", manager ],
          [ :get, "/api/v1/admin/w9_reviews/#{review.id}", admin ],
          [ :get, "/api/v1/admin/w9_reviews/#{review.id}/masked_copy", admin ],
          [ :post, "/api/v1/admin/w9_reviews/#{review.id}/agency_copy", admin ],
          [ :post, "/api/v1/admin/w9_reviews/#{review.id}/apply", admin ]
        ].each do |verb, path, actor|
          public_send(verb, path, headers: headers(actor), as: :json)
          expect(response).to have_http_status(:not_found), "#{verb} #{path}"
        end
        get "/api/v1/client/w9_reviews", params: { status: "all" }, headers: headers(manager)
        expect(response.parsed_body["data"]).to be_empty
        get "/api/v1/admin/w9_reviews", params: { status: "all" }, headers: headers(admin)
        expect(response.parsed_body["data"]).to be_empty

        get "/api/v1/admin/employees/#{contractor.id}/w9", headers: headers(admin)
        body = response.parsed_body["data"]
        expect(body.to_json).not_to include(review.employee_w9_submission_id.to_s.then { |id| "\"submission_id\":#{id}" })
        expect(body.dig("onboarding", "quarantined_at")).to be_present

        in_company do
          expect { W9EvidenceCopy.new(review_request: review, actor: admin).masked! }
            .to raise_error(W9EvidenceCopy::AccessDenied)
          expect { W9ReviewDecision.new(review_request: review, actor: admin).apply! }.to raise_error(W9ReviewDecision::Conflict)
        end

        get "/api/v1/admin/w9_reviews", params: { status: "quarantined" }, headers: headers(admin)
        expect(response).to have_http_status(:unprocessable_entity)
        post "/api/v1/admin/w9_reviews/incidents?reason=Incident+12", headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        incident = { reason: "Incident 12 follow-up" }
        post "/api/v1/admin/w9_reviews/incidents", params: incident, headers: headers(accountant), as: :json
        expect(response).to have_http_status(:forbidden)
        post "/api/v1/admin/w9_reviews/incidents", params: incident, headers: headers(admin), as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["data"].map { |row| row["id"] }).to eq([ review.id ])
        expect(AuditLog.where(action: "employee_w9#incident_access").sole.metadata).to include("reason" => "Incident 12 follow-up")

        post "/api/v1/admin/w9_reviews/#{review.id}/release_quarantine", params: { reason: "Owner confirmed the address" },
          headers: headers(admin), as: :json
        expect(response).to have_http_status(:ok)
        expect(review.reload.status).to eq("pending")
      end

      it "sends and audits no copy of a W-9 quarantined while the copy was being prepared" do
        review = signed_review_for(contractor, admin)
        quarantine = -> { in_company { W9Quarantine.quarantine!(review: review, actor: admin) } }

        allow_any_instance_of(R2StorageService).to receive(:download_with_limit).and_wrap_original do |original, *args, **options|
          original.call(*args, **options).tap { quarantine.call }
        end
        expect { in_company { W9EvidenceCopy.new(review_request: review, actor: admin).masked! } }
          .to raise_error(W9EvidenceCopy::AccessDenied)

        in_company { W9Quarantine.release!(review: review, actor: admin, reason: "Owner confirmed the address") }
        allow_any_instance_of(W9OfficialPdf).to receive(:generate).and_wrap_original do |original, *args|
          original.call(*args).tap { quarantine.call }
        end
        expect { in_company { W9EvidenceCopy.new(review_request: review, actor: admin).agency! } }
          .to raise_error(W9EvidenceCopy::AccessDenied)
        expect(AuditLog.where(action: %w[employee_w9#masked_copy employee_w9#agency_copy])).to be_empty
      end

      it "gives incident access only in the person's own session, with current access, before reading any row" do
        review = signed_review_for(contractor, admin)
        in_company { W9Quarantine.quarantine!(review: review, actor: admin) }
        open_incident = ->(actor) { W9Quarantine.open_incident!(actor: actor, company: company, reason: "Incident 12 follow-up") }
        release = -> { W9Quarantine.release!(review: review, actor: admin, reason: "Owner confirmed the address") }

        in_company do
          allow(Current).to receive(:impersonated_session?).and_return(true)
          expect(EmployeeW9ReviewRequest).not_to receive(:quarantined)
          expect { open_incident.call(admin) }.to raise_error(W9Quarantine::Denied)
          expect { release.call }.to raise_error(W9Quarantine::Denied)
          allow(Current).to receive(:impersonated_session?).and_return(false)

          outsider = create(:user, role: :org_admin, company: create(:company), clerk_id: "clerk_s2_outsider")
          expect { open_incident.call(outsider) }.to raise_error(W9Quarantine::Denied)
          expect { W9Quarantine.open_incident!(actor: admin, company: company, reason: " ") }.to raise_error(W9Quarantine::Invalid)

          # The caller's copy of the user still says org_admin.
          User.where(id: admin.id).update_all(role: "accountant")
          expect { release.call }.to raise_error(W9Quarantine::Denied)
          expect(review.reload.status).to eq("quarantined")
        end
      end

      it "refuses to undo a quarantine, without saying whether there is one, to anyone lacking incident access" do
        quarantined = signed_review_for(contractor, admin)
        in_company { W9Quarantine.quarantine!(review: quarantined, actor: admin) }
        answers = lambda do |actor|
          [ quarantined.id, 0 ].product([ "", "Owner confirmed the address" ]).map do |id, reason|
            post "/api/v1/admin/w9_reviews/#{id}/release_quarantine", params: { reason: reason }, headers: headers(actor), as: :json
            [ response.status, response.parsed_body["error"] ]
          end
        end
        denied = [ 403, "Client configuration access is required to undo a quarantine." ]

        expect(answers.call(accountant)).to all(eq(denied))
        allow(Current).to receive(:impersonated_session?).and_return(true)
        expect(answers.call(admin)).to all(eq(denied))
        allow(Current).to receive(:impersonated_session?).and_return(false)
        expect(answers.call(admin).map(&:first)).to eq([ 422, 200, 404, 404 ])
      end

      it "checks incident access before the reason when undoing a quarantine" do
        review = signed_review_for(contractor, admin)
        in_company do
          W9Quarantine.quarantine!(review: review, actor: admin)
          expect { W9Quarantine.release!(review: review, actor: accountant, reason: "") }.to raise_error(W9Quarantine::Denied)
          allow(Current).to receive(:impersonated_session?).and_return(true)
          expect { W9Quarantine.release!(review: review, actor: admin, reason: "") }.to raise_error(W9Quarantine::Denied)
          allow(Current).to receive(:impersonated_session?).and_return(false)
          expect { W9Quarantine.release!(review: review, actor: admin, reason: "") }.to raise_error(W9Quarantine::Invalid)
          expect(review.reload.status).to eq("quarantined")
        end
      end

      it "answers 404 w9_quarantined when a W-9 is quarantined while someone is deciding it" do
        review = signed_review_for(contractor, admin)
        %i[apply! reject!].each do |decision|
          allow_any_instance_of(W9ReviewDecision).to receive(decision).and_wrap_original do |original, *args, **options, &block|
            in_company { W9Quarantine.quarantine!(review: review, actor: admin) }
            original.call(*args, **options, &block)
          end
        end

        [ [ "admin", admin ], [ "client", manager ] ].each do |namespace, actor|
          [ [ "apply", {} ], [ "invalid", { reason: "identity_doubt" } ] ].each do |action, body|
            post "/api/v1/#{namespace}/w9_reviews/#{review.id}/#{action}", params: body, headers: headers(actor), as: :json
            expect(response).to have_http_status(:not_found), "#{namespace} #{action}: #{response.body}"
            expect(response.parsed_body).to include("code" => "w9_quarantined").and(satisfy { |json| !json.key?("data") })
            in_company { W9Quarantine.release!(review: review, actor: admin, reason: "Owner confirmed the address") }
          end
        end
      end

      it "hands the admins' notice to a job, and stays quarantined when the job can't be queued" do
        review = signed_review_for(contractor, admin)
        allow(SendW9QuarantinedNoticeJob).to receive(:perform_later).and_raise("queue unavailable")
        post "/api/v1/admin/w9_reviews/#{review.id}/quarantine", headers: headers(admin), as: :json
        expect(response).to have_http_status(:ok)
        expect(SendW9QuarantinedNoticeJob).to have_received(:perform_later).with(review.id).once
        expect(review.reload.status).to eq("quarantined")
      end

      it "checks access again under the lock, so access lost mid-request stops a quarantine and a release" do
        review = signed_review_for(contractor, admin)
        allow(W9Quarantine).to receive(:quarantine!).and_wrap_original do |original, **args, &block|
          User.where(id: args[:actor].id).update_all(client_access_level: "viewer")
          original.call(**args, &block)
        end
        post "/api/v1/client/w9_reviews/#{review.id}/quarantine", headers: headers(manager), as: :json
        expect(response).to have_http_status(:forbidden)
        expect(review.reload.status).to eq("pending")

        allow(W9Quarantine).to receive(:quarantine!).and_call_original
        in_company { W9Quarantine.quarantine!(review: review, actor: admin) }
        allow(W9Quarantine).to receive(:release!).and_wrap_original do |original, **args, &block|
          User.where(id: args[:actor].id).update_all(role: "accountant")
          original.call(**args, &block)
        end
        post "/api/v1/admin/w9_reviews/#{review.id}/release_quarantine", params: { reason: "Owner confirmed the address" },
          headers: headers(admin), as: :json
        expect(response).to have_http_status(:forbidden)
        expect(review.reload.status).to eq("quarantined")
      end

      it "refuses a viewer and a manager whose company turned quarantine_w9 off" do
        review = signed_review_for(contractor, admin)
        ClientOperatingProfile.where(company_id: company.id).delete_all
        slice2_client_portal!(company, manager_actions: { quarantine_w9: false })
        post "/api/v1/client/w9_reviews/#{review.id}/quarantine", headers: headers(manager), as: :json
        expect(response).to have_http_status(:forbidden)
        expect(review.reload.status).to eq("pending")
      end
    end
  end
end
