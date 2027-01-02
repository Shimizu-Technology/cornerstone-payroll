# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Employee W-4 signing", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers
  include W4ReviewSpecHelpers

  let(:company) { create(:company, subdomain_slug: "w4-signing") }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:worker) { create(:user, role: :portal_employee, organization: company.organization, company: company, clerk_id: "user_w4_signer") }
  let(:employee) do
    create(:employee, company: company, first_name: "Ana", middle_name: "Maria", last_name: "D’Áñon-Cruz",
      name_suffix: "Jr.", ssn_encrypted: "900-43-1010", hire_date: Date.new(2026, 5, 1))
  end
  let!(:link) { EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active") }
  let(:origin) { "https://w4-signing.shimizu-technology.com" }
  let(:identity) { { first_name: "Ana", last_name: "D’Áñon-Cruz", middle_initial: "M", address_line1: "101 Sample St", city: "Agana", state: "GU", zip: "96910", nonresident_alien: false } }
  let(:year) { 2026 }
  let(:w4_enabled) { false }
  let(:drt_reference) { "synthetic DRT answer" }
  let(:storage) { instance_double(R2StorageService) }
  let(:objects) { {} }
  let(:ceremony) do
    W4CeremonyVersion.create!(company: company, version: "synthetic-approved", text: W4EmployeeSigning::DRAFT_TEXT,
      status: "approved", approved_at: 1.day.ago, approval_reference: "Synthetic test approval")
  end

  around { |example| travel_to(Time.utc(2026, 6, 20, 17, 45)) { example.run } }

  before do
    company.client_operating_profiles.create!(
      effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
      employee_portal_enabled: true, options: { "subdomain_enabled" => true, "employee_portal" => { "features" => { "tax_forms" => true, "w4_requests" => w4_enabled } } }
    )
    activate_employee_app!(company)
    stub_w4_fingerprint_key!
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with(W4GoLiveGates::DRT_REFERENCE_ENV).and_return(drt_reference)
    allow(MfaPolicy).to receive(:enabled?).and_return(true)
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:upload_immutable_private) { |key, bytes, **| objects[key] = bytes; key }
    allow(storage).to receive(:download_with_limit) { |key, **| objects[key] }
    allow(storage).to receive(:delete) { |key| objects.delete(key) }
  end

  def headers(actor: worker, for_link: link, request_origin: origin, **claims)
    bearer(actor.clerk_id, azp: request_origin, **{ fva: [ 0, 1 ], two_factor_enabled: true }.merge(claims))
      .merge("Origin" => request_origin, "X-Employee-Link-Id" => for_link.id.to_s)
  end

  def save_step(step, values = {}, ssn: nil, draft_id: nil, edition: year, payload_sha256: nil)
    patch "/api/v1/employee/w4/draft", params: { year: edition, step: step, w4_entries: values, ssn: ssn,
      draft_id: draft_id, payload_sha256: payload_sha256 }, headers: headers, as: :json
  end

  def assert_error(status, code)
    expect(response).to have_http_status(status)
    expect(response.parsed_body.fetch("code")).to eq(code)
    expect(response.headers.fetch("Cache-Control")).to include("no-store")
  end

  def prepare_form(answers: {}, reviewed: true)
    save_step("identity", identity, ssn: "900-43-1010")
    expect(response).to have_http_status(:ok), response.body
    id = response.parsed_body.fetch("id")
    {
      "filing" => { filing_status: "married" },
      "jobs" => { w4_step2_multiple_jobs: true },
      "credits" => { step3_children_credit: "2200.00", w4_dependent_credit: "2210.25" },
      "adjustments" => { additional_withholding: "9.53" },
      "exempt" => { withholding_exempt: false }
    }.merge(answers).each do |step, fields|
      save_step(step, fields, draft_id: id)
      expect(response).to have_http_status(:ok), response.body
    end
    form = response.parsed_body
    return form unless reviewed

    save_step("review", draft_id: id, payload_sha256: form.fetch("preview").fetch("payload_sha256"))
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def confirm(form, **claims)
    post "/api/v1/employee/w4/confirm",
      params: { draft_id: form.fetch("id"), payload_sha256: form.fetch("review").fetch("payload_sha256") },
      headers: headers(**claims), as: :json
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def submit_form(form, authorization, typed_name: "Ana M. Danon Cruz", claims: {}, **overrides)
    reviewed = authorization.fetch("review")
    shown_ceremony = authorization.fetch("ceremony")
    post "/api/v1/employee/w4/sign", params: {
      draft_id: form.fetch("id"), payload_sha256: reviewed.fetch("payload_sha256"), w4_entries: reviewed.fetch("entries"),
      ceremony_version_id: shown_ceremony.fetch("id"), ceremony_digest: shown_ceremony.fetch("digest"), typed_name: typed_name
    }.merge(overrides), headers: headers(**claims), as: :json
  end

  it "returns the module-off response for an authenticated employee" do
    get "/api/v1/employee/w4", headers: headers
    assert_error(:not_found, "module_switched_off")
    post "/api/v1/employee/w4/sign", params: {}, headers: headers, as: :json
    assert_error(:not_found, "module_switched_off")
  end

  context "with the module enabled" do
    before { enable_w4_review!(company, admin) }

    it "keeps signing unreachable for real companies with its switch off, even with an approved ceremony" do
      ceremony
      get "/api/v1/employee/w4", headers: headers
      expect(response.parsed_body).to include("can_sign" => false)
      post "/api/v1/employee/w4/sign", params: {}, headers: headers, as: :json
      assert_error(:not_found, "w4_signing_unavailable")
    end

    it "closes W-4 history, signing and paper W-4 uploads to a 1099 contractor" do
      get "/api/v1/employee/w4", headers: headers
      expect(response).to have_http_status(:ok)

      employee.update_columns(employment_type: "contractor")
      get "/api/v1/employee/w4", headers: headers
      expect(response).to have_http_status(:not_found)
      get "/api/v1/employee/w4_uploads", headers: headers
      expect([ response.status, response.body ]).to eq([ 404, "" ])
      get "/api/v1/employee/context", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("features")).not_to include("withholding", "w4_drafts")
    end

    it "returns the module-off response for paper history while preserving its own upload switch" do
      get "/api/v1/employee/w4_uploads", headers: headers
      assert_error(:not_found, "module_switched_off")
    end

    context "with self-service switched on" do
      let(:w4_enabled) { true }

      def expect_signing_closed(code, status: :forbidden)
        get "/api/v1/employee/context", headers: headers
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("features", "w4_drafts")).to be_falsey
        {
          get: "draft", patch: "draft", delete: "draft", post: "confirm"
        }.each do |method, action|
          public_send(method, "/api/v1/employee/w4/#{action}", headers: headers)
          assert_error(status, code)
        end
        post "/api/v1/employee/w4/sign", params: {}, headers: headers, as: :json
        assert_error(status, code)
      end

      it "closes the entry point and signing APIs when Digital W-4 is turned off" do
        ceremony
        activation = CompanyModuleSwitch.open.find_by!(company: company, key: "hr.w4_digital")
        ModuleSwitch.turn_off!(company, activation.key, actor: admin, expected_id: activation.id, reason: "Test rollback")
        expect_signing_closed("module_switched_off", status: :not_found)
      end

      it "lists an open W-4 request on the app context until it is answered" do
        ceremony
        get "/api/v1/employee/context", headers: headers
        expect(response.parsed_body.dig("features", "w4_drafts")).to be(true)
        expect(response.parsed_body).not_to have_key("w4_request")

        OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
          wording: "optional_update", status: "sent", sent_at: 1.day.ago, sent_by: admin)
        get "/api/v1/employee/context", headers: headers
        expect(response.parsed_body.fetch("w4_request")).to eq(
          "state" => "open", "wording" => "optional_update", "requested_on" => "2026-06-20"
        )

        create(:employee_change_request, company: company, employee: employee, requested_by: admin)
          .update_columns(request_kind: "w4", status: EmployeeChangeRequest.statuses.fetch("rejected"),
            reviewed_at: Time.current, reviewed_by_id: admin.id)
        get "/api/v1/employee/context", headers: headers
        expect(response.parsed_body).not_to have_key("w4_request")
      end

      # Same rule as the tracker's Open request count: open while the sign-up
      # link lives (14 days), past the 7-day bulk-skip window.
      it "keeps a 10-day-old W-4 request on the app context, and never fails on a queued or failed send" do
        ceremony
        send = OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
          wording: "please_complete", status: "sent", sent_at: 10.days.ago, sent_by: admin)
        get "/api/v1/employee/context", headers: headers
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("w4_request")).to include("state" => "open", "wording" => "please_complete")

        send.update_columns(sent_at: 15.days.ago)
        get "/api/v1/employee/context", headers: headers
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).not_to have_key("w4_request")

        OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
          wording: "please_complete", status: "queued", sent_at: nil, sent_by: admin)
        get "/api/v1/employee/context", headers: headers
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).not_to have_key("w4_request")
      end

      it "closes the entry point and signing APIs when the DRT answer is missing" do
        ceremony
        allow(ENV).to receive(:[]).with(W4GoLiveGates::DRT_REFERENCE_ENV).and_return(nil)
        expect_signing_closed("w4_drt_answer_missing")
        get "/api/v1/employee/w4", headers: headers
        expect(response.parsed_body).to include("can_sign" => false, "has_draft" => false)
      end

      it "closes the entry point and signing APIs when MFA is disabled even with a fresh second factor" do
        ceremony
        allow(MfaPolicy).to receive(:enabled?).and_return(false)
        expect_signing_closed("w4_mfa_not_enforced")
      end

      def record_test_lock_in!(amount: "40.00", filing_status: "single", **changes)
        attributes = { agency: "drt", letter_type: "lock_in", letter_date: "2026-04-01", received_on: "2026-05-01",
          begin_on: "2026-06-01", filing_status: filing_status, reference: "TEST-LOCK-A",
          adjustments: { additional_withholding: amount } }.merge(changes)
        activation = CompanyModuleSwitch.open.find_by!(company: company, key: W4LockInGuard::KEY)
        W4WithholdingLetterRecording.new(employee: employee.reload, actor: admin, attributes: attributes).call!(activation: activation)
      end

      it "refuses crossing and lower withholding at Review while a release is future-dated" do
        ceremony
        load Rails.root.join("db/seeds/tax_configs.rb")
        record_test_lock_in!(amount: "0", filing_status: "head_of_household")
        record_test_lock_in!(letter_type: "release", begin_on: "2026-06-22", reference: "TEST-LOCK-RELEASE")
        get "/api/v1/employee/w4", headers: headers
        expect(response.parsed_body["locked_by_tax_agency"]).to be(true)
        form = prepare_form(reviewed: false)
        save_step("review", draft_id: form.fetch("id"), payload_sha256: form.dig("preview", "payload_sha256"))
        assert_error(:unprocessable_content, "w4_lock_in_decrease")
        expect(EmployeeW4Signature.count).to eq(0)

        travel 21.hours
        get "/api/v1/employee/w4", headers: headers
        expect(response.parsed_body["locked_by_tax_agency"]).to be(false)
        save_step("review", draft_id: form.fetch("id"), payload_sha256: form.dig("preview", "payload_sha256"))
        expect(response).to have_http_status(:ok), response.body
      end

      it "checks again at signing under the lock and permits a strict increase" do
        ceremony
        load Rails.root.join("db/seeds/tax_configs.rb")
        form = prepare_form
        approved = confirm(form)
        record_test_lock_in!
        submit_form(form, approved)
        assert_error(:unprocessable_content, "w4_lock_in_decrease")
        expect(EmployeeW4Signature.count).to eq(0)
        expect(objects).to be_empty

        id = form.fetch("id")
        save_step("filing", { filing_status: "single" }, draft_id: id)
        save_step("jobs", { w4_step2_multiple_jobs: false }, draft_id: id)
        save_step("credits", { w4_dependent_credit: "0" }, draft_id: id)
        save_step("adjustments", { additional_withholding: "90.00" }, draft_id: id)
        save_step("exempt", { withholding_exempt: false }, draft_id: id)
        preview = response.parsed_body.fetch("preview")
        save_step("review", draft_id: id, payload_sha256: preview.fetch("payload_sha256"))
        expect(response).to have_http_status(:ok), response.body
        valid = response.parsed_body
        submit_form(valid, confirm(valid))
        expect(response).to have_http_status(:created), response.body
      end

      it "resolves a valid signature that cannot be applied on the later lock-in payroll" do
        ceremony
        load Rails.root.join("db/seeds/tax_configs.rb")
        create(:pay_period, company: company, start_date: "2026-06-13", end_date: "2026-06-22", pay_date: "2026-06-26")
        record_test_lock_in!(begin_on: "2026-06-23")
        form = prepare_form
        submit_form(form, confirm(form))
        expect(response).to have_http_status(:created), response.body
        request = EmployeeChangeRequest.w4.pending.sole
        target = request.w4_timing.default_target
        expect(target.pay_date).to eq(Date.new(2026, 6, 26))
        request.apply!(actor: admin, effective_on: target.effective_on, target_pay_date: target.pay_date.iso8601)
        expect(request.reload).to be_rejected
        expect(JSON.parse(request.review_notes)).to include("reason" => "lock_in_decrease")
        expect(request.employee_w4_signature).to be_present
      end

      it "limits the link to five mismatches in 24 hours and audits those comparisons without digits" do
        ceremony
        5.times do
          save_step("identity", identity, ssn: "900-43-2222")
          assert_error(:unprocessable_content, "w4_ssn_mismatch")
        end
        rows = AuditLog.where(action: "employee_w4#ssn_mismatch", company: company)
        expect(rows.size).to eq(5)
        expect(rows.pluck(:record_id, :metadata).uniq).to eq([ [ link.id, { "employee_id" => employee.id } ] ])

        save_step("identity", identity, ssn: "900-43-1010")
        assert_error(:too_many_requests, "w4_ssn_attempt_limit")
        expect(response.parsed_body["error"]).to include("Ask your manager for a paper W-4.")
        expect(rows.count).to eq(5)
        expect(EmployeeW4Draft.for_link(link)).not_to exist

        travel 24.hours
        save_step("identity", identity, ssn: "900-43-1010")
        expect(response).to have_http_status(:ok), response.body
      end

      it "counts mismatches on existing drafts across discard and restart" do
        ceremony
        save_step("identity", identity, ssn: "900-43-1010")
        expect(response).to have_http_status(:ok), response.body
        first_id = response.parsed_body.fetch("id")
        2.times do
          save_step("identity", identity, draft_id: first_id, ssn: "900-43-2222")
          assert_error(:unprocessable_content, "w4_ssn_mismatch")
        end

        delete "/api/v1/employee/w4/draft", headers: headers
        expect(response).to have_http_status(:no_content)
        save_step("identity", identity, ssn: "900-43-1010")
        expect(response).to have_http_status(:ok), response.body
        second_id = response.parsed_body.fetch("id")
        expect(second_id).not_to eq(first_id)
        3.times do
          save_step("identity", identity, draft_id: second_id, ssn: "900-43-2222")
          assert_error(:unprocessable_content, "w4_ssn_mismatch")
        end

        save_step("identity", identity, draft_id: second_id, ssn: "900-43-1010")
        assert_error(:too_many_requests, "w4_ssn_attempt_limit")
        expect(EmployeeW4Draft.for_link(link).sole.ssn_last4).to eq("1010")

        delete "/api/v1/employee/w4/draft", headers: headers
        expect(response).to have_http_status(:no_content)
        save_step("identity", identity, ssn: "900-43-1010")
        assert_error(:too_many_requests, "w4_ssn_attempt_limit")
        expect(AuditLog.where(action: "employee_w4#ssn_mismatch", company: company).count).to eq(5)
      end

      it "reports a missing SSN before requesting a match" do
        ceremony
        employee.update_columns(ssn_encrypted: nil)
        get "/api/v1/employee/w4/draft", headers: headers
        expect(response.parsed_body).to include("ssn_on_file" => false)
        save_step("identity", identity, ssn: "900-43-2222")
        assert_error(:unprocessable_content, "w4_ssn_missing")
        expect(response.parsed_body["error"]).to eq("Your SSN isn't on file. Give your manager a paper W-4.")
        expect(AuditLog.where(action: "employee_w4#ssn_mismatch", company: company)).not_to exist
      end

      it "blocks signing for a terminated employee with an active link" do
        employee.update_columns(status: "inactive", termination_date: PayrollBusinessClock.today - 1)
        expect(link.reload).to be_active
        get "/api/v1/employee/w4", headers: headers
        expect(response.parsed_body).to include("can_sign" => false)
        get "/api/v1/employee/w4/draft", headers: headers
        assert_error(:not_found, "w4_signing_unavailable")
      end

      it "resumes at filing after the employee removes an exempt claim" do
        ceremony
        form = prepare_form(reviewed: false, answers: { "exempt" => { withholding_exempt: true } })
        id = form.fetch("id")
        save_step("exempt", { withholding_exempt: false }, draft_id: id)
        expect(response.parsed_body).to include("steps" => [ "identity" ])
        get "/api/v1/employee/w4/draft", headers: headers
        expect(response.parsed_body.dig("draft", "steps")).to eq([ "identity" ])
        expect(response.parsed_body.fetch("draft")).not_to have_key("preview")
      end

      it "requires the Step 3 total and applies the amount the employee signs" do
        ceremony
        form = prepare_form(reviewed: false)
        save_step("credits", { step3_children_credit: "2200", step3_other_dependents_credit: "500", w4_dependent_credit: "" }, draft_id: form.fetch("id"))
        assert_error(:unprocessable_content, "w4_invalid_entries")
        expect(response.parsed_body["error"]).to include("total for Step 3")
        delete "/api/v1/employee/w4/draft", headers: headers

        form = prepare_form(answers: { "credits" => {
          step3_children_credit: "2200", step3_other_dependents_credit: "500", w4_dependent_credit: "2700"
        } })
        expect(form.dig("review", "entries")).to include("step3_children_credit" => "2200.00", "step3_other_dependents_credit" => "500.00",
          "w4_dependent_credit" => "2700.00")
        submit_form(form, confirm(form))
        expect(response).to have_http_status(:created), response.body
        request = EmployeeChangeRequest.w4.pending.sole
        election = request.apply!(actor: admin, effective_on: request.w4_timing.default_target.effective_on)
        expect(election.w4_dependent_credit).to eq(2700)
      end

      it "prefills an existing election with blanks and two-decimal amounts" do
        ceremony
        employee.employee_w4_elections.create!(company: company, source: "staff", reason: "Synthetic W-4", created_by: admin,
          effective_on: PayrollBusinessClock.today, filing_status: "married", w4_form_version: 2026,
          w4_signed_on: PayrollBusinessClock.today, w4_dependent_credit: 500, additional_withholding: 3.5)
        get "/api/v1/employee/w4/draft", headers: headers
        expect(response.parsed_body.fetch("suggested_entries")).to include("filing_status" => "married",
          "w4_dependent_credit" => "500.00", "additional_withholding" => "3.50", "w4_step4b_deductions" => nil)
        expect(response.parsed_body.fetch("suggested_entries")).not_to have_key("nonresident_alien")

        save_step("identity", identity.except(:nonresident_alien), ssn: "900-43-1010")
        assert_error(:unprocessable_content, "w4_invalid_entries")
        expect(EmployeeW4Draft.where(employee: employee)).to be_empty

        save_step("identity", identity, ssn: "900-43-1010")
        expect(response).to have_http_status(:ok)
        get "/api/v1/employee/w4/draft", headers: headers
        expect(response.parsed_body.dig("draft", "entries", "nonresident_alien")).to be(false)
      end

      it "omits identifier-shaped profile text from identity prefill and keeps valid ZIP+4" do
        ceremony
        employee.update_columns(address_line1: "101 Sample St", address_line2: "Unit ９００–４３–１０１０",
          city: "EIN 00-1234567", state: "900-71-0001", zip: "96910-0101", name_suffix: "900-43-2222")

        get "/api/v1/employee/w4/draft", headers: headers

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("suggested_entries")).to include("first_name" => "Ana",
          "address_line1" => "101 Sample St", "address_line2" => nil, "city" => nil, "state" => nil, "zip" => "96910-0101")
        expect(response.body).not_to include("９００–４３–１０１０", "00-1234567", "900-71-0001", "900-43-2222")

        employee.update_columns(zip: "90043-1010")
        get "/api/v1/employee/w4/draft", headers: headers
        expect(response.parsed_body.dig("suggested_entries", "zip")).to be_nil
      end

      it "clears a resident's jobs-step NRA notation before review" do
        ceremony
        form = prepare_form(answers: { "jobs" => { w4_step2_multiple_jobs: true, nra_notation: true } })

        expect(form.dig("entries", "nra_notation")).to be(false)
        expect(form.dig("review", "entries", "nra_notation")).to be(false)
      end

      it "prefills a current exempt certificate without payroll's filing status" do
        ceremony
        employee.employee_w4_elections.create!(company: company, source: "staff", reason: "Synthetic W-4", created_by: admin,
          effective_on: PayrollBusinessClock.today, filing_status: "single", w4_form_version: 2026,
          w4_signed_on: PayrollBusinessClock.today, exempt_tax_year: 2026, withholding_exempt: true)
        get "/api/v1/employee/w4/draft", headers: headers
        expect(response.parsed_body.fetch("suggested_entries")).to include("withholding_exempt" => true, "exempt_intent" => true,
          **W4EmployeeEntries::ADJUSTABLE.index_with(nil))
        expect(response.parsed_body.fetch("suggested_entries")).not_to have_key("nonresident_alien")
      end

      it "limits draft reads and saves to the linked employee" do
        ceremony
        client_viewer = create(:user, :with_client_assignment, role: :client, company: company,
          organization: company.organization, clerk_id: "user_w4_viewer", client_access_level: "viewer")
        other_company = create(:company)
        other_worker = create(:user, role: :portal_employee, company: other_company,
          organization: other_company.organization, clerk_id: "user_w4_cross_company")

        [ client_viewer, other_worker ].each do |actor|
          get "/api/v1/employee/w4/draft", headers: headers(actor: actor)
          expect(response).to have_http_status(:not_found)
          patch "/api/v1/employee/w4/draft", params: { year: year, step: "identity", w4_entries: identity },
            headers: headers(actor: actor), as: :json
          expect(response).to have_http_status(:not_found)
        end
      end

      it "refuses first-factor-only authentication and requires a fresh second factor" do
        ceremony
        post "/api/v1/employee/w4/sign", params: {}, headers: headers(two_factor_enabled: false), as: :json
        assert_error(:forbidden, "mfa_enrollment_required")
        post "/api/v1/employee/w4/sign", params: {}, headers: headers(fva: [ 0, -1 ]), as: :json
        assert_error(:forbidden, "mfa_required")
        post "/api/v1/employee/w4/sign", params: {}, headers: headers(fva: [ 0, 10 ]), as: :json
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body.dig("clerk_error", "metadata", "reverification")).to eq("level" => "second_factor", "afterMinutes" => 10)
      end

      it "refuses former, staff, client, impersonation and another worker's link" do
        client = create(:user, :with_client_assignment, role: :client, company: company,
          organization: company.organization, clerk_id: "user_w4_client")
        other = create(:user, role: :portal_employee, company: company,
          organization: company.organization, clerk_id: "user_w4_other")
        link.update!(status: "former", former_access_until: 1.month.from_now)
        post "/api/v1/employee/w4/sign", params: {}, headers: headers, as: :json
        expect(response).to have_http_status(:not_found)
        link.update!(status: "active", former_access_until: nil)
        [ client, admin, other ].each do |actor|
          post "/api/v1/employee/w4/sign", params: {}, headers: headers(actor: actor), as: :json
          expect(response).to have_http_status(:not_found)
        end
        post "/api/v1/employee/w4/sign", params: {}, headers: headers(act: { sub: "user_staff" }), as: :json
        expect(response).to have_http_status(:not_found)
        post "/api/v1/employee/w4/sign", params: {}, headers: headers.merge(ViewAsGrant::HEADER => "synthetic-support-grant"), as: :json
        assert_error(:forbidden, "view_as_read_only")
      end

      it "refuses an SSN mismatch, an unsupported edition, missing fingerprint credentials and out-of-order pages" do
        ceremony
        save_step("identity", identity, ssn: "900-43-2222")
        assert_error(:unprocessable_content, "w4_ssn_mismatch")
        save_step("identity", identity, ssn: "900-43-1010", edition: 2025)
        assert_error(:unprocessable_content, "w4_edition_unavailable")
        save_step("review")
        assert_error(:conflict, "w4_unvisited_step")
        allow(Rails.application.credentials).to receive(:[]).with(:W4_SSN_FINGERPRINT_KEY_V1).and_return(nil)
        save_step("identity", identity, ssn: "900-43-1010")
        assert_error(:service_unavailable, "w4_fingerprint_unavailable")
      end
      it "refuses a draft (or future approval) at a real company before rendering a signing screen" do
        W4CeremonyVersion.create!(company: company, version: "draft", text: W4EmployeeSigning::DRAFT_TEXT)
        W4CeremonyVersion.create!(company: company, version: "future", text: W4EmployeeSigning::DRAFT_TEXT,
          status: "approved", approved_at: 1.day.from_now, approval_reference: "Synthetic future approval")
        expect_signing_closed("w4_ceremony_unavailable")
      end

      it "rejects malformed inputs, including TINs in form fields" do
        ceremony
        save_step("identity", identity.merge(ssn: "900-43-1010"), ssn: "900-43-1010")
        assert_error(:unprocessable_content, "w4_invalid_entries")
        save_step("identity", identity.merge(address_line2: "900-43-1010"), ssn: "900-43-1010")
        assert_error(:unprocessable_content, "w4_invalid_entries")
        save_step("identity", identity, ssn: "900-55-4321")
        assert_error(:unprocessable_content, "w4_ssn_mismatch")
      end

      it "requires the exact review, signature ceremony, active Clerk session and matching legal name" do
        ceremony
        preview = prepare_form(reviewed: false)
        save_step("review", draft_id: preview.fetch("id"), payload_sha256: "0" * 64)
        assert_error(:conflict, "w4_payload_changed")
        shown = { "review" => preview.fetch("preview"), "ceremony" => { "id" => ceremony.id.to_s, "digest" => ceremony.digest } }
        submit_form(preview, shown)
        assert_error(:conflict, "w4_unvisited_step")
        save_step("review", draft_id: preview.fetch("id"), payload_sha256: shown.dig("review", "payload_sha256"))
        reviewed = response.parsed_body
        submit_form(reviewed, shown)
        assert_error(:conflict, "w4_confirmation_required")
        authorized = confirm(reviewed)
        submit_form(reviewed, authorized, claims: { sid: "sess_different" })
        assert_error(:conflict, "w4_confirmation_required")
        submit_form(reviewed, authorized, claims: { sid: nil })
        assert_error(:forbidden, "w4_session_unavailable")
        submit_form(reviewed, authorized, typed_name: "Some Other Name")
        assert_error(:unprocessable_content, "w4_name_mismatch")
        submit_form(reviewed, authorized, ceremony_digest: "f" * 64)
        assert_error(:conflict, "w4_ceremony_changed")
        submit_form(reviewed, authorized, payload_sha256: "f" * 64)
        assert_error(:conflict, "w4_payload_changed")
        submit_form(reviewed, authorized, w4_entries: authorized.dig("review", "entries").merge("w4_dependent_credit" => "999.00"))
        assert_error(:conflict, "w4_payload_changed")
        employee.update!(ssn_encrypted: "900-43-1011")
        submit_form(reviewed, authorized)
        assert_error(:unprocessable_content, "w4_ssn_mismatch")
        expect(EmployeeW4Signature.count).to eq(0)
        expect(EmployeeChangeRequest.w4.count).to eq(0)
      end

      it "records immutable masked evidence, queues review, and lets the employee download their own copy" do
        ceremony
        form = prepare_form
        expect(form.fetch("entries")).not_to have_key("ssn")
        get "/api/v1/employee/w4/draft", headers: headers
        expect(response.parsed_body.dig("draft", "review")).to eq(form.fetch("review"))
        expect(response.body).not_to include("900-43-1010", W4SsnFingerprint.compute("900-43-1010"))
        authorization = confirm(form)
        submit_form(form, authorization, typed_name: "Ana Maria D'Áñon-Cruz Jr.")
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body).to include("received_on" => "2026-06-21", "due_on" => "2026-06-21")
        request = EmployeeChangeRequest.w4.pending.sole
        signature = request.employee_w4_signature
        expect(signature.payload_sha256).to eq(form.dig("review", "payload_sha256"))
        expect(signature.ssn_last4).to eq("1010")
        expect(signature.payload).not_to have_key("ssn")
        expect(signature.session_ref_sha256).to eq(Digest::SHA256.hexdigest("sess_user_w4_signer"))
        expect(signature.second_factor_verified_at).to eq(Time.current - 2.minutes)
        expect(signature.visited_steps.keys).to match_array(W4EmployeeSigning::STEPS + [ "confirm" ])
        expect(request.proposed_changes).to include("w4_dependent_credit" => "2210.25", "additional_withholding" => "9.53")
        expect(AuditLog.where(action: "employee_w4#signed", record_id: signature.id)).to exist
        expect(PortalNotificationEvent.where(event_type: %w[w4_submitted w4_received]).count).to eq(2)
        expect(EmployeeW4Draft.count).to eq(0)

        get "/api/v1/employee/w4/#{signature.id}/pdf", headers: headers
        expect(response).to have_http_status(:ok)
        expect(response.headers["Content-Disposition"]).to start_with("attachment")
        expect(Digest::SHA256.hexdigest(response.body)).to eq(signature.pdf_sha256)
        pdf = PDF::Reader.new(StringIO.new(response.body))
        expect(pdf.page_count).to eq(5)
        expect(pdf.pages.first.text).to include("***-**-1010")
        expect(pdf.pages.first.text).not_to include("900-43-1010")

        # Another request closes something during the slow storage read, while
        # this one's query cache still holds it open.
        profiles = ClientOperatingProfile.where(company_id: company.id)
        options = profiles.pick(:options)
        [ -> { EmployeeAccountLink.where(id: link.id).update_all(status: "revoked") },
          -> { profiles.update_all(employee_portal_enabled: false) },
          -> { profiles.update_all(options: options.deep_merge("employee_portal" => { "features" => { "tax_forms" => false } })) } ].each_with_index do |change, index|
          allow(storage).to receive(:download_with_limit) do |key, **|
            ActiveRecord::Base.uncached(dirties: false, &change)
            objects[key]
          end
          get "/api/v1/employee/w4/#{signature.id}/pdf", headers: headers
          expect(response).to have_http_status(:not_found), "change #{index}: #{response.status}"
          link.update_columns(status: "active")
          profiles.update_all(employee_portal_enabled: true, options: options)
        end
        allow(storage).to receive(:download_with_limit) { |key, **| objects[key] }

        objects[signature.pdf_storage_key] = "tampered"
        get "/api/v1/employee/w4/#{signature.id}/pdf", headers: headers
        assert_error(:service_unavailable, "w4_copy_unavailable")

        submit_form(form, authorization)
        assert_error(:conflict, "w4_draft_changed")
        expect(EmployeeW4Signature.count).to eq(1)
        expect(request.reload).to be_pending
      end

      it "binds review, signing and PDF history to the presenting employer link" do
        ceremony
        other_company = create(:company, organization: company.organization, subdomain_slug: "w4-other-employer")
        other_employee = create(:employee, company: other_company)
        other_link = EmployeeAccountLink.create!(company: other_company, employee: other_employee, user: worker, status: "active")
        other_company.client_operating_profiles.create!(
          effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
          employee_portal_enabled: true, options: { "subdomain_enabled" => true, "employee_portal" => { "features" => { "tax_forms" => true, "w4_requests" => true } } }
        )
        activate_employee_app!(other_company)
        other_admin = create(:user, role: :org_admin, organization: other_company.organization, company: other_company)
        enable_w4_review!(other_company, other_admin)
        other_headers = headers(for_link: other_link, request_origin: "https://w4-other-employer.shimizu-technology.com")

        get "/api/v1/employee/w4/draft", headers: other_headers
        assert_error(:forbidden, "w4_ceremony_unavailable")
        W4CeremonyVersion.create!(company: other_company, version: "synthetic-other-approved", text: ceremony.text,
          status: "approved", approved_at: 1.day.ago, approval_reference: "Synthetic other company approval")

        form = prepare_form
        get "/api/v1/employee/w4/draft", headers: other_headers
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["draft"]).to be_nil
        post "/api/v1/employee/w4/confirm",
          params: { draft_id: form.fetch("id"), payload_sha256: form.dig("review", "payload_sha256") }, headers: other_headers, as: :json
        assert_error(:conflict, "w4_draft_changed")

        submit_form(form, confirm(form))
        expect(response).to have_http_status(:created), response.body
        signature_id = response.parsed_body.fetch("id")
        get "/api/v1/employee/w4", headers: other_headers
        expect(response.parsed_body.fetch("signatures")).to be_empty
        get "/api/v1/employee/w4/#{signature_id}/pdf", headers: other_headers
        expect(response).to have_http_status(:not_found)
      end

      it "preserves the ZIP+4 form entry without allowing the record SSN in that field" do
        ceremony
        save_step("identity", identity.merge(zip: "90043-1010"), ssn: "900-43-1010")
        assert_error(:unprocessable_content, "w4_invalid_entries")
        form = prepare_form(answers: {})
        save_step("identity", identity.merge(zip: "96910-0101"), draft_id: form.fetch("id"))
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("entries", "zip")).to eq("96910-0101")
      end

      it "clears exempt choices on the certificate and applies the engine's exempt placeholders" do
        ceremony
        form = prepare_form(answers: { "exempt" => { withholding_exempt: true } })
        submit_form(form, confirm(form))
        expect(response).to have_http_status(:created), response.body
        request = EmployeeChangeRequest.w4.pending.sole
        expect(request.employee_w4_signature.payload).to include("withholding_exempt" => true, "exempt_tax_year" => 2026,
          "filing_status" => nil, "w4_step2_multiple_jobs" => nil, "w4_dependent_credit" => nil)
        target = request.w4_timing.default_target
        election = request.w4_timing.append!(actor: admin, source: "employee_esigned", target: target)
        expect(election).to have_attributes(filing_status: "single", withholding_exempt: true,
          exempt_tax_year: 2026, w4_step2_multiple_jobs: false, w4_dependent_credit: 0)
      end

      it "keeps the previous W-4 pending when a second signature cannot store its PDF" do
        ceremony
        first = prepare_form
        submit_form(first, confirm(first))
        expect(response).to have_http_status(:created)
        previous = EmployeeChangeRequest.w4.pending.sole

        second = prepare_form
        authorization = confirm(second)
        allow(storage).to receive(:upload_immutable_private).and_raise(R2StorageService::UploadError, "Synthetic storage failure")
        submit_form(second, authorization)
        assert_error(:service_unavailable, "w4_copy_unavailable")
        expect(previous.reload).to be_pending
        expect(EmployeeW4Signature.count).to eq(1)
        expect(EmployeeW4Draft.for_link(link).sole.id.to_s).to eq(second.fetch("id"))
      end

      it "uploads before locking and reconciles the PDF if the draft changes during upload" do
        ceremony
        form = prepare_form
        authorization = confirm(form)
        uploaded_key = nil
        allow(storage).to receive(:upload_immutable_private) do |key, bytes, **|
          uploaded_key = key
          objects[key] = bytes
          EmployeeW4Draft.for_link(link).delete_all
        end
        expect(W4ReviewSubmission).to receive(:signed!).and_wrap_original do |submission, **arguments, &block|
          expect(uploaded_key).to be_present
          submission.call(**arguments, &block)
        end
        allow(storage).to receive(:delete).and_raise(R2StorageService::UploadError, "Synthetic cleanup failure")

        submit_form(form, authorization)
        assert_error(:conflict, "w4_draft_changed")
        expect(EmployeeW4Signature.count).to eq(0)
        expect(EmployeeChangeRequest.w4.count).to eq(0)
        expect(PortalUploadCleanup.where(company_id: company.id, file_key: uploaded_key)).to exist
      end

      it "shows draft availability and the four review outcomes without staff notes" do
        ceremony
        path = "/api/v1/employee/w4"
        get path, headers: headers
        expect(response.parsed_body).to include("has_draft" => false)

        form = prepare_form
        get path, headers: headers
        expect(response.parsed_body).to include("has_draft" => true)
        submit_form(form, confirm(form))
        expect(response).to have_http_status(:created)
        applied = EmployeeChangeRequest.w4.pending.sole
        applied.apply!(actor: admin, effective_on: applied.w4_timing.default_target.effective_on)

        form = prepare_form
        submit_form(form, confirm(form))
        expect(response).to have_http_status(:created)
        prior = EmployeeChangeRequest.w4.pending.sole
        form = prepare_form
        submit_form(form, confirm(form))
        expect(response).to have_http_status(:created)
        recent = EmployeeChangeRequest.w4.pending.sole

        get path, headers: headers
        expect(response.parsed_body).to include("has_draft" => false)
        expect(response.parsed_body.fetch("signatures").pluck("status")).to eq(%w[pending superseded applied])

        recent.reject!(actor: admin, invalid_reason: "identity_doubt", review_notes: "Synthetic internal note")
        expect(prior.reload).to be_pending
        get path, headers: headers
        expect(response.parsed_body.fetch("signatures").first).to include("status" => "invalid",
          "rejection_reason" => "The signer's identity could not be verified")
        expect(response.body).not_to include("Synthetic internal note")
      end

      it "lets a grant view history and download the masked copy without accessing the draft ceremony" do
        ceremony
        form = prepare_form
        submit_form(form, confirm(form))
        expect(response).to have_http_status(:created)
        signature = EmployeeW4Signature.sole
        prepare_form

        support = create(:user, company: company, organization: company.organization, role: :super_admin,
          view_as_allowed: true, clerk_id: "user_w4_support")
        token = SecureRandom.urlsafe_base64(32)
        ViewAsGrant.create!(company: company, staff_user: support, target_employee: employee,
          token_digest: Digest::SHA256.hexdigest(token), reason: "Synthetic support check", mode: "view_only", expires_at: 30.minutes.from_now)
        support_headers = headers(actor: support).merge(ViewAsGrant::HEADER => token)

        get "/api/v1/employee/context", headers: support_headers
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.fetch("features")).to include("withholding" => true)
        expect(response.parsed_body.fetch("features")).not_to have_key("w4_drafts")

        get "/api/v1/employee/w4", headers: support_headers
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to include("can_sign" => false, "has_draft" => false)
        expect(response.parsed_body.fetch("signatures").pluck("id")).to eq([ signature.id.to_s ])
        get "/api/v1/employee/w4/#{signature.id}/pdf", headers: support_headers
        expect(response).to have_http_status(:ok)
        expect(Digest::SHA256.hexdigest(response.body)).to eq(signature.pdf_sha256)
        expect(AuditLog.find_by!(action: "employee_w4#employee_copy", record_id: signature.id).real_user_id).to eq(support.id)

        get "/api/v1/employee/w4/draft", headers: support_headers
        expect(response).to have_http_status(:not_found)
        [ [ :patch, "draft" ], [ :delete, "draft" ], [ :post, "confirm" ], [ :post, "sign" ] ].each do |method, segment|
          public_send(method, "/api/v1/employee/w4/#{segment}", headers: support_headers, params: {}, as: :json)
          assert_error(:forbidden, "view_as_read_only")
        end
        expect(EmployeeW4Draft.for_link(link)).to exist
      end

      it "discards only this link's draft and expires saved drafts at 24 hours" do
        ceremony
        form = prepare_form
        expect(EmployeeW4Draft.for_link(link).sole.expires_at).to eq(24.hours.from_now)
        travel 24.hours
        get "/api/v1/employee/w4/draft", headers: headers
        expect(response.parsed_body["draft"]).to be_nil
        expect { DeleteExpiredW4DraftsJob.perform_now }.to change(EmployeeW4Draft, :count).by(-1)
        prepare_form
        delete "/api/v1/employee/w4/draft", headers: headers
        expect(response).to have_http_status(:no_content)
        expect(EmployeeW4Draft.where(id: form.fetch("id"))).not_to exist
        expect(EmployeeW4Draft.for_link(link)).not_to exist
      end
    end
  end
  context "in the guarded demo" do
    let(:w4_enabled) { true }
    let(:company) { create_live_demo_company(organization: create(:organization), subdomain_slug: "w4-signing") }
    let(:worker) do
      create(:user, role: :portal_employee, organization: company.organization, company: company,
        clerk_id: "user_w4_signer", email: "w4-worker@demo.example.test")
    end

    around do |example|
      original = ENV[DemoOutbound::ENV_KEY]
      ENV[DemoOutbound::ENV_KEY] = "w4-worker@demo.example.test"
      example.run
    ensure
      ENV[DemoOutbound::ENV_KEY] = original
    end

    it "uses the versioned draft ceremony only after the demo toggle is switched on" do
      allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
        .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 184, protected_tables: 184 })
      EmployeeAppSwitch::Enforcement.reset_cache!
      enable_w4_review!(company, admin)
      expect(CompanyFeatures.for(company).employee_portal_feature?(:w4_requests)).to be(true)
      get "/api/v1/employee/context", headers: headers
      expect(response.parsed_body.dig("features", "w4_drafts")).to be(true)
      form = prepare_form
      sign_screen = confirm(form)
      expect(sign_screen.dig("ceremony", "text")).to eq(W4EmployeeSigning::DRAFT_TEXT)
      submit_form(form, sign_screen)
      expect(response).to have_http_status(:created), response.body
      expect(EmployeeW4Signature.sole.ceremony_version).to have_attributes(status: "draft", version: W4EmployeeSigning::DRAFT_VERSION)
    end
  end
end
