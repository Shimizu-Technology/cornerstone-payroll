# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Forms tracker (onboarding MVP-1)", type: :request do
  include EmployeeLinkHelpers
  include W9SpecHelpers
  include W4ReviewSpecHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Example Bakery") }
  let(:staff) { create(:user, company: company, role: :admin, clerk_id: "user_forms_staff") }
  let(:manager) { client_user("user_forms_manager") }
  let(:viewer) { client_user("user_forms_viewer", client_access_level: "viewer") }

  def client_user(clerk_id, **attributes)
    create(:user, company: company, role: :client, clerk_id: clerk_id, **attributes).tap do |user|
      CompanyAssignment.create!(user: user, company: company)
    end
  end

  def base(actor)
    "/api/v1/#{actor.client? ? 'client' : 'admin'}/forms_tracker/#{company.id}"
  end

  def headers(actor)
    bearer(actor.clerk_id).merge("X-Company-Id" => company.id.to_s)
  end

  def data
    response.parsed_body.fetch("data")
  end

  def elect!(employee, source:, signed_on: nil)
    EmployeeW4Election.create!(
      EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.except(:w4_effective_on).merge(
        company: company, employee: employee, effective_on: Date.new(2026, 1, 1), w4_signed_on: signed_on,
        source: source, reason: "Synthetic tracker fixture"
      )
    )
  end

  def workers(count, prefix: "worker")
    Array.new(count) do |index|
      create(:employee, company: company, first_name: "Worker", last_name: format("Number %02d", index),
        email: "#{prefix}#{index}@example.test", phone: "671-555-#{format('%04d', index)}")
    end
  end

  def start_batch(actor, ids, key: SecureRandom.uuid)
    post "#{base(actor)}/batches", headers: headers(actor), params: { employee_ids: ids, request_key: key }, as: :json
  end

  # 10:00 Guam on today's Guam date, which is midnight UTC: a few minutes
  # earlier is still the same Guam day but the previous UTC day, so a cap
  # counted by UTC day would come out wrong. Frozen around the whole example,
  # setup included, so the app's profile (effective today) and every record
  # share one clock wherever the wall clock is.
  around(:each, :guam_morning) do |example|
    morning = PayrollBusinessClock.today.in_time_zone(PayrollBusinessClock.zone).change(hour: 10)
    travel_to(morning) { example.run }
  end

  before do
    enable_employee_app!(company)
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
    allow(MfaPolicy).to receive(:recently_verified_second_factor?).and_return(true)
  end

  describe "open requests" do
    it "counts only requests still waiting on the worker, never a paper received or a W-4 awaiting review" do
      waiting, papered, reviewing = workers(3, prefix: "open")
      invite!(waiting, actor: staff)
      [ waiting, papered, reviewing ].each do |employee|
        OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
          wording: "please_complete", status: "sent", sent_at: 2.days.ago, sent_by: staff)
      end
      EmployeeW4Election.create!(
        EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.except(:w4_effective_on).merge(
          company: company, employee: papered, effective_on: Date.current, w4_signed_on: Date.current,
          received_on: Date.current, source: "paper", reason: "Synthetic tracker fixture"
        )
      )
      review = create(:employee_change_request, company: company, employee: reviewing, requested_by: staff)
      review.update_columns(request_kind: "w4")

      get base(staff), headers: headers(staff)
      expect(response).to have_http_status(:ok)
      rows = data["rows"].index_by { |row| row["employee_id"] }
      # w4_turn says whose turn it is (in their app, not signed up yet); the count still reads awaiting_worker.
      expect(rows[waiting.id]).to include("awaiting_worker" => true, "review_id" => nil, "w4_turn" => "app_not_signed_up")
      expect(rows[papered.id]).to include("request_line" => "Paper received", "status" => "paper_on_file", "awaiting_worker" => false,
        "w4_turn" => nil)
      expect(rows[reviewing.id]).to include("request_line" => "Signed, ready to review", "awaiting_worker" => false,
        "review_id" => review.id, "w4_turn" => nil)
      expect(data.dig("counts", "open_request")).to eq(1)
    end
  end

  describe "review permissions and W-9 open requests" do
    let(:accountant) do
      create(:user, role: :accountant, company: company, organization: company.organization, clerk_id: "user_forms_accountant")
    end
    let(:contractor) do
      create(:employee, :contractor, company: company, email: "tracker.w9@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)
    end

    before do
      stub_w9_fingerprint_key!
      allow(Rails.application.credentials).to receive(:[]).with(:W4_SSN_FINGERPRINT_KEY_V1).and_return("synthetic-w4-spec-key")
    end

    # enable_employee_app! already gave the company a profile: turn its client portal on.
    def client_portal!(manager_actions: {})
      TenantScope.with_company(company.id) do
        profile = ClientOperatingProfile.where(company_id: company.id).order(:version).last
        portal = (profile.options["client_portal"] || {}).merge("manager_actions" => manager_actions.transform_keys(&:to_s))
        profile.update_columns(client_portal_enabled: true, options: profile.options.merge("client_portal" => portal))
      end
    end

    def form_modules_on!
      TenantScope.with_company(company.id) do
        enable_w9_digital!(company, staff)
        enable_signed_form_uploads!(company, staff)
        enable_w4_review!(company, staff)
      end
    end

    def form_requests_on!
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_on!(company, "hr.checklists", actor: staff, expected_id: nil)
        ModuleSwitch.turn_on!(company, ModuleSwitch::FORM_REQUESTS_KEY, actor: staff, expected_id: nil,
          checks: { "manager_two_step" => "Synthetic managers set up", "manager_walkthrough" => "Synthetic walkthrough passed" },
          session_claims: second_factor_claims(staff))
      end
    end

    def permissions_for(actor)
      get base(actor), headers: headers(actor)
      expect(response).to have_http_status(:ok), response.body
      data["permissions"].slice("can_send", "can_review_w4", "can_review_w9")
    end

    it "offers Review only where the review screens open" do
      # Nothing is on yet: no one can review.
      expect(permissions_for(staff)).to include("can_review_w4" => false, "can_review_w9" => false)
      form_modules_on!
      expect(permissions_for(staff)).to eq("can_send" => true, "can_review_w4" => true, "can_review_w9" => true)

      # A staff accountant can't send invites but can review: the flags are separate.
      expect(permissions_for(accountant)).to eq("can_send" => false, "can_review_w4" => true, "can_review_w9" => true)

      # Client manager: the forms are on, but the client gate (portal, form requests) is off.
      expect(permissions_for(manager)).to include("can_send" => true, "can_review_w4" => false, "can_review_w9" => false)
      client_portal!(manager_actions: { review_w9: false })
      expect(permissions_for(manager)).to include("can_review_w4" => false, "can_review_w9" => false)
      form_requests_on!
      # The gate is open; the client turned W-9 review off for managers.
      expect(permissions_for(manager)).to include("can_review_w4" => true, "can_review_w9" => false)
      get "/api/v1/client/w9_reviews", headers: headers(manager)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/client/w4_reviews", headers: headers(manager)
      expect(response).to have_http_status(:ok)

      # Viewers never review, and their rows carry no request or review details.
      get base(viewer), headers: headers(viewer)
      expect(data["permissions"]).to include("can_review_w4" => false, "can_review_w9" => false)
    end

    it "never offers Review under Sign in as" do
      form_modules_on!
      get base(staff), headers: bearer(staff.clerk_id, act: { "sub" => "user_support_agent" }).merge("X-Company-Id" => company.id.to_s)
      expect(response).to have_http_status(:ok)
      expect(data["permissions"]).to include("view_only" => true, "can_review_w4" => false, "can_review_w9" => false)
    end

    it "counts W-9 links and W-4 requests waiting on the worker, and points signed W-9s at their review" do
      form_modules_on!
      waiting = contractor
      signed = create(:employee, :contractor, company: company, email: "tracker.signed@example.test",
        ssn_encrypted: "900-43-2020")
      failed = create(:employee, :contractor, company: company, email: "tracker.failed@example.test",
        ssn_encrypted: "900-43-3030")
      employee = create(:employee, company: company, email: "tracker.w4@example.test")
      TenantScope.with_company(company.id) do
        [ [ waiting, "delivered" ], [ signed, "sent" ], [ failed, "failed" ] ].each do |person, delivery|
          EmployeeW9Invite.create!(company: company, employee: person, invited_by: staff, recipient_email: person.email,
            email_binding_confirmed_at: Time.current, email_binding_confirmed_by: staff, token_digest: SecureRandom.hex(32),
            status: "pending", expires_at: 7.days.from_now).update_columns(delivery_status: delivery)
        end
        OnboardingFormSend.create!(company_id: company.id, employee: employee, form_kind: "w4", channel: "invite",
          wording: "please_complete", status: "sent", sent_at: 2.days.ago, sent_by: staff)
      end
      review = TenantScope.with_company(company.id) do
        W9PaperUploadService.new(company: company, employee: signed, actor: staff, file: synthetic_pdf_upload,
          received_on: Date.current, legibility_confirmed: true).call!.review_request
      end

      get base(staff), headers: headers(staff)
      expect(response).to have_http_status(:ok)
      rows = data["rows"].to_h { |row| [ [ row["employee_id"], row["form"] ], row ] }
      expect(rows[[ waiting.id, "w9" ]]).to include("awaiting_worker" => true, "review_id" => nil, "request_line" => start_with("W-9 link sent"))
      expect(rows[[ signed.id, "w9" ]]).to include("status" => "ready_to_review", "awaiting_worker" => false, "review_id" => review.id)
      expect(rows[[ failed.id, "w9" ]]).to include("awaiting_worker" => false, "request_line" => "W-9 link email failed")
      expect(rows[[ employee.id, "w4" ]]).to include("awaiting_worker" => true)
      expect(data.dig("counts", "open_request")).to eq(2)

      # A client viewer sees statuses only: no request line, open request or review.
      get base(viewer), headers: headers(viewer)
      expect(data["rows"]).to all(satisfy { |row| (row.keys & %w[awaiting_worker w4_turn review_id request_line open_request_on]).empty? })
      expect(data.dig("counts", "open_request")).to eq(0)
    end
  end

  describe "Sign in as" do
    let(:act) { { act: { "sub" => "user_support_agent" } } }

    def act_headers(actor)
      headers(actor).merge(bearer(actor.clerk_id, **act))
    end

    it "shows the tracker read-only and refuses every write and preview, for staff and managers" do
      employee = create(:employee, company: company, email: "sign.in.as@example.test")
      batch = OnboardingFormBatch.create!(company: company, form_kind: "w4", request_key: SecureRandom.uuid, status: "running",
        started_by: staff, started_by_staff: true, selected_count: 1, started_at: Time.current)

      [ staff, manager ].each do |actor|
        get base(actor), headers: act_headers(actor)
        expect(response).to have_http_status(:ok)
        expect(data["permissions"]).to include("view_only" => true, "can_send" => false, "can_record_search" => false,
          "can_change_setting" => false)

        requests = [
          [ :post, "#{base(actor)}/preview", { employee_ids: [ employee.id ] } ],
          [ :post, "#{base(actor)}/batches", { employee_ids: [ employee.id ], request_key: SecureRandom.uuid } ],
          [ :post, "#{base(actor)}/batches/#{batch.id}/cancel", {} ],
          [ :post, "#{base(actor)}/employees/#{employee.id}/w4_invite", {} ],
          [ :post, "#{base(actor)}/employees/#{employee.id}/paper_search", { form_kind: "w4", reason: "Checked the cabinet" } ],
          [ :put, "#{base(actor)}/settings", { redo_all: true } ]
        ]
        requests.each do |verb, path, params|
          public_send(verb, path, headers: act_headers(actor), params: params, as: :json)
          expect(response).to have_http_status(:forbidden), "#{verb} #{path} answered #{response.status}"
          expect(response.parsed_body).to include("code" => "view_as_read_only")
        end
      end
      expect(OnboardingFormSend.count).to eq(0)
      expect(EmployeeFormSearch.count).to eq(0)
      expect(batch.reload).to be_running
      expect(OnboardingFormSetting.where(company: company)).not_to exist
    end

    it "is refused again inside the services" do
      employee = create(:employee, company: company, email: "service.guard@example.test")
      Current.set(clerk_impersonated: true) do
        expect { OnboardingForms::W4Invite.call(employee: employee, actor: staff) }
          .to raise_error(EmployeeLinks::Forbidden, /Exit Sign in as/)
        expect { OnboardingForms::Settings.update!(company: company, actor: staff, redo_all: true) }
          .to raise_error(EmployeeLinks::Forbidden)
        expect { OnboardingForms::PaperSearch.record!(employee: employee, actor: staff, form_kind: "w4", reason: "Looked") }
          .to raise_error(EmployeeLinks::Forbidden)
        expect { OnboardingForms::Batch.preview(company: company, actor: staff, employee_ids: [ employee.id ]) }
          .to raise_error(EmployeeLinks::Forbidden)
      end
    end
  end

  describe "staff capabilities" do
    it "needs client configuration access for every admin tracker write" do
      %w[preview start_batch cancel_batch w4_invite paper_search update_settings].each do |action|
        expect(StaffRolePolicy.capability_for(controller_path: "api/v1/admin/onboarding_forms", action_name: action))
          .to eq(:manage_client_configuration)
      end
      expect(StaffRolePolicy.capability_for(controller_path: "api/v1/admin/onboarding_forms", action_name: "show")).to be_nil

      accountant = create(:user, company: company, role: :accountant, clerk_id: "user_forms_accountant")
      employee = create(:employee, company: company, email: "accountant.case@example.test")
      get base(accountant), headers: headers(accountant)
      expect(response).to have_http_status(:ok)
      post "#{base(accountant)}/employees/#{employee.id}/w4_invite", headers: headers(accountant), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(OnboardingFormSend.count).to eq(0)
    end
  end

  describe "viewing" do
    it "shows a client viewer names, form, status and due date only, and refuses every send (acceptance 11)" do
      employee = create(:employee, company: company, email: "viewer.case@example.test")
      elect!(employee, source: "quickbooks_history")

      get base(viewer), headers: headers(viewer)
      expect(response).to have_http_status(:ok)
      row = data["rows"].first
      expect(row.keys).to contain_exactly("employee_id", "name", "form", "status", "status_label", "due_on")
      expect(row).to include("status" => "on_file_elsewhere")
      expect(data["permissions"]).to include("view_only" => true, "can_send" => false)
      expect(data).not_to have_key("daily_remaining")

      post "#{base(viewer)}/employees/#{employee.id}/w4_invite", headers: headers(viewer), as: :json
      expect(response).to have_http_status(:forbidden)
      post "#{base(viewer)}/preview", headers: headers(viewer), params: { employee_ids: [ employee.id ] }, as: :json
      expect(response).to have_http_status(:forbidden)
      start_batch(viewer, [ employee.id ])
      expect(response).to have_http_status(:forbidden)
      post "#{base(viewer)}/employees/#{employee.id}/paper_search", headers: headers(viewer),
        params: { form_kind: "w4", reason: "Looked" }, as: :json
      expect(response).to have_http_status(:forbidden)
      put "#{base(viewer)}/settings", headers: headers(viewer), params: { redo_all: true }, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(OnboardingFormSend.count + EmployeeFormSearch.count + OnboardingFormBatch.count).to eq(0)
    end

    it "never shows a viewer a batch, and a viewer's reads never write" do
      employee = create(:employee, company: company, email: "batch.viewer@example.test")
      batch = OnboardingFormBatch.create!(company: company, form_kind: "w4", request_key: SecureRandom.uuid, status: "running",
        started_by: staff, started_by_staff: true, selected_count: 1, excluded_count: 1, started_at: 1.hour.ago,
        exclusions: [ { employee_id: 999, name: "Excluded Synthetic", reason: "Add email first" } ])
      OnboardingFormSend.create!(company_id: company.id, employee: employee, batch: batch, form_kind: "w4",
        wording: "please_complete", status: "queued", sent_by: staff, updated_at: 1.hour.ago)
      expect(OnboardingForms::Batch).not_to receive(:nudge!)
      expect(OnboardingFormBatchJob).not_to receive(:perform_later)

      get base(viewer), headers: headers(viewer)
      expect(response).to have_http_status(:ok)
      expect(data["batch"]).to be_nil
      expect(data["other_batch"]).to be_nil
      expect(data["counts"]).to include("no_email" => 0, "never_received" => 0, "open_request" => 0)
      expect(response.body).not_to include("Excluded Synthetic")

      get "#{base(viewer)}/batches/#{batch.id}", headers: headers(viewer)
      expect(response).to have_http_status(:forbidden)
      get "#{base(viewer)}/blank_forms", headers: headers(viewer), params: { form: "w4", employee_ids: employee.id.to_s }
      expect(response).to have_http_status(:forbidden)
      expect(batch.reload).to be_running
    end

    it "keeps the W-4 batch's card when a W-9 batch starts after it, so its left-out rows stay visible" do
      finished = ->(kind, started_at, exclusions) do
        OnboardingFormBatch.create!(company: company, form_kind: kind, request_key: SecureRandom.uuid, status: "finished",
          started_by: manager, started_by_staff: false, selected_count: 1, excluded_count: exclusions.size, started_at: started_at,
          finished_at: started_at + 1.minute, exclusions: exclusions)
      end
      finished.call("w4", 3.days.ago, [])
      w4 = finished.call("w4", 2.hours.ago, [ { employee_id: 998, name: "Left Out Synthetic", reason: "Add email first" } ])
      w9 = finished.call("w9", 1.hour.ago, [])

      get base(manager), headers: headers(manager)
      expect(response).to have_http_status(:ok)
      expect(data["batch"]).to include("id" => w9.id, "form_kind" => "w9")
      expect(data["other_batch"]).to include("id" => w4.id, "form_kind" => "w4")
      expect(data["other_batch"]["excluded"]).to contain_exactly(include("name" => "Left Out Synthetic", "reason" => "Add email first"))

      # Older than a day: no card, as for the latest batch.
      w4.update!(started_at: 2.days.ago)
      get base(manager), headers: headers(manager)
      expect(data["other_batch"]).to be_nil
    end

    it "never shows another company's batch as the second card" do
      other_company = create(:company, name: "Harbor Synthetic Co")
      batch_for = ->(owner, kind, started_at) do
        OnboardingFormBatch.create!(company: owner, form_kind: kind, request_key: SecureRandom.uuid, status: "finished",
          started_by: manager, started_by_staff: false, selected_count: 1, excluded_count: 0, started_at: started_at,
          finished_at: started_at + 1.minute, exclusions: [])
      end
      w9 = batch_for.call(company, "w9", 1.hour.ago)
      # Newer than this company's W-9 batch and of the other kind: exactly what the second card would pick, but not ours.
      batch_for.call(other_company, "w4", 30.minutes.ago)
      batch_for.call(other_company, "w9", 10.minutes.ago)

      get base(manager), headers: headers(manager)
      expect(response).to have_http_status(:ok)
      expect(data["batch"]).to include("id" => w9.id)
      expect(data["other_batch"]).to be_nil
    end

    it "lets a client manager see the full tracker with counts for their company" do
      missing = create(:employee, company: company, email: "missing.synthetic@example.test")
      imported = create(:employee, company: company, email: "imported@example.test")
      elect!(imported, source: "legacy_profile")
      no_email = create(:employee, company: company, email: nil)

      get base(manager), headers: headers(manager)
      expect(response).to have_http_status(:ok)
      by_id = data["rows"].index_by { |row| row["employee_id"] }
      expect(by_id[missing.id]).to include("status" => "missing", "never_received" => true, "default_selected" => true,
        "masked_email" => "m••••@example.test")
      expect(by_id[imported.id]).to include("status" => "on_file_elsewhere", "default_selected" => false)
      expect(by_id[no_email.id]).to include("no_email" => true, "send_block" => "Add email first")
      expect(data["counts"]).to include("no_email" => 1, "never_received" => 2)
      expect(data["permissions"]).to include("can_send" => true, "can_print_codes" => false, "staff" => false)
    end

    it "counts the never-received W-4s someone searched paper for apart from new hires nobody looked for" do
      new_hire = create(:employee, company: company, email: "new.hire@example.test")
      searched = create(:employee, company: company, email: "searched@example.test")
      elect!(searched, source: "legacy_profile")
      EmployeeFormSearch.create!(company: company, employee: searched, recorded_by: staff, form_kind: "w4",
        outcome: "not_found", reason: "Checked the paper files", recorded_at: Time.current)

      get base(manager), headers: headers(manager)
      by_id = data["rows"].index_by { |row| row["employee_id"] }
      expect(by_id[new_hire.id]).to include("status" => "missing", "never_received" => true, "search" => nil)
      expect(by_id[searched.id]).to include("status" => "missing_no_paper_found", "never_received" => true)
      expect(data["counts"]).to include("never_received" => 2, "never_received_searched" => 1)

      get base(viewer), headers: headers(viewer)
      expect(data["counts"]).to include("never_received" => 0, "never_received_searched" => 0)
    end
  end

  describe "Send W-4 invite" do
    it "invites to the email on file with the optional wording for an election in effect (acceptance 9)" do
      employee = create(:employee, company: company, email: "elsewhere@example.test")
      elect!(employee, source: "quickbooks_history")

      post "#{base(manager)}/employees/#{employee.id}/w4_invite", headers: headers(manager), as: :json
      expect(response).to have_http_status(:ok)
      expect(data).to include("status" => "sent", "channel" => "invite", "email_status" => "sent")
      expect(EmployeeLinks::InviteEmail).to have_received(:deliver).with(
        hash_including(form_request: have_attributes(wording: "optional_update"))
      )
      link = EmployeeAccountLink.find_by!(employee: employee)
      expect(link.invite_email).to eq("elsewhere@example.test")
      expect(OnboardingFormSend.last).to have_attributes(employee_id: employee.id, wording: "optional_update",
        status: "sent", employee_account_link_id: link.id, sent_by_id: manager.id)

      # Right away, a second send waits out the cooldown.
      post "#{base(manager)}/employees/#{employee.id}/w4_invite", headers: headers(manager), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to match(/Wait 10 minutes before sending again/)

      # After it, a second send replaces the open invite with a fresh link.
      travel 11.minutes do
        post "#{base(manager)}/employees/#{employee.id}/w4_invite", headers: headers(manager), as: :json
        expect(data).to include("channel" => "resend")
      end
      expect(OnboardingFormSend.where(employee: employee).count).to eq(2)
    end

    it "counts single invites toward the company's 200 a day", :guam_morning do
      employee = create(:employee, company: company, email: "capped@example.test")
      3.times do
        OnboardingFormBatch.create!(company: company, request_key: SecureRandom.uuid, status: "finished", started_by: staff,
          selected_count: 50, started_at: Time.current, finished_at: Time.current)
      end
      others = workers(49, prefix: "single")
      others.each do |other|
        OnboardingFormSend.create!(company_id: company.id, employee: other, form_kind: "w4", channel: "invite",
          wording: "please_complete", status: "sent", sent_at: Time.current, sent_by: manager)
      end
      get base(manager), headers: headers(manager)
      expect(data["daily_remaining"]).to eq(1)

      post "#{base(manager)}/employees/#{employee.id}/w4_invite", headers: headers(manager), as: :json
      expect(response).to have_http_status(:ok)
      post "#{base(manager)}/employees/#{others.first.id}/w4_invite", headers: headers(manager), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("200 W-4 invites today")
    end

    it "throttles tracker sends per session" do
      throttle = Rack::Attack.throttles.fetch("forms_tracker_send/session")
      key = lambda do |method, path|
        throttle.block.call(Rack::Attack::Request.new(Rack::MockRequest.env_for(path, method: method, "REMOTE_ADDR" => "203.0.113.9")))
      end
      expect(throttle.limit).to eq(30)
      expect(key.call("POST", "/api/v1/client/forms_tracker/#{company.id}/employees/12/w4_invite")).to be_present
      expect(key.call("POST", "/api/v1/admin/forms_tracker/#{company.id}/batches")).to be_present
      # A format suffix routes to the same action and is throttled too.
      expect(key.call("POST", "/api/v1/admin/forms_tracker/#{company.id}/batches.json")).to be_present
      expect(key.call("POST", "/api/v1/client/forms_tracker/#{company.id}/employees/12/w4_invite.JSON")).to be_present
      # Any suffix at all, not only letters and digits.
      expect(key.call("POST", "/api/v1/admin/forms_tracker/#{company.id}/batches.foo-bar")).to be_present
      expect(key.call("POST", "/api/v1/client/forms_tracker/#{company.id}/employees/12/w4_invite.a_b.c%20d")).to be_present
      expect(key.call("GET", "/api/v1/admin/forms_tracker/#{company.id}")).to be_nil
      expect(key.call("POST", "/api/v1/admin/forms_tracker/#{company.id}/preview")).to be_nil
    end

    it "doesn't route a send path with a format suffix, so the throttle sees the only way in" do
      %w[admin client].each do |side|
        base_path = "/api/v1/#{side}/forms_tracker/#{company.id}"
        expect(Rails.application.routes.recognize_path("#{base_path}/batches", method: :post))
          .to include(action: "start_batch")
        [ "#{base_path}/batches.foo-bar", "#{base_path}/batches.json", "#{base_path}/employees/12/w4_invite.foo-bar" ].each do |path|
          expect { Rails.application.routes.recognize_path(path, method: :post) }
            .to raise_error(ActionController::RoutingError), path
        end
      end
    end

    it "starts nothing from a send path with a non-alphanumeric format suffix" do
      people = workers(1)
      expect do
        post "#{base(manager)}/batches.foo-bar", params: { employee_ids: people.map(&:id), request_key: SecureRandom.uuid },
          headers: headers(manager), as: :json
      rescue ActionController::RoutingError
        nil # the test env may raise instead of rendering the 404
      end.not_to change(OnboardingFormBatch, :count)
      expect(response.status).to eq(404) if response
    end

    it "uses the please-complete wording for a worker with no W-4" do
      employee = create(:employee, company: company, email: "nothing@example.test")
      post "#{base(staff)}/employees/#{employee.id}/w4_invite", headers: headers(staff), as: :json
      expect(response).to have_http_status(:ok)
      expect(EmployeeLinks::InviteEmail).to have_received(:deliver).with(
        hash_including(form_request: have_attributes(wording: "please_complete"))
      )
    end

    it "refuses a worker with no email, and never takes an address from the request" do
      employee = create(:employee, company: company, email: nil)
      post "#{base(manager)}/employees/#{employee.id}/w4_invite", headers: headers(manager),
        params: { email: "chosen@example.test" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Add email first")
      expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
    end
  end

  describe "bulk W-4 invites" do
    it "refuses 51 people and sends 50 (acceptance 4)" do
      people = workers(51)
      start_batch(manager, people.map(&:id))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Select between 1 and 50 people.")

      start_batch(manager, people.first(50).map(&:id))
      expect(response).to have_http_status(:accepted)
      expect(data).to include("status" => "running")
      expect(data["counts"]).to include("selected" => 50, "queued" => 50)
      perform_enqueued_jobs

      get "#{base(manager)}/batches/#{data['id']}", headers: headers(manager)
      expect(data).to include("status" => "finished")
      expect(data["counts"]).to include("sent" => 50, "queued" => 0)
      expect(EmployeeLinks::InviteEmail).to have_received(:deliver).exactly(50).times
      expect(AuditLog.where(company: company, action: "onboarding_form#batch_started").count).to eq(1)
    end

    it "excludes rows without email and open requests, with their reasons (acceptance 5)" do
      ready = create(:employee, company: company, email: "ready@example.test")
      no_email = create(:employee, company: company, email: nil)
      asked = create(:employee, company: company, email: "asked@example.test")
      post "#{base(manager)}/employees/#{asked.id}/w4_invite", headers: headers(manager), as: :json

      post "#{base(manager)}/preview", headers: headers(manager),
        params: { employee_ids: [ ready.id, no_email.id, asked.id ] }, as: :json
      expect(response).to have_http_status(:ok)
      expect(data["recipients"].map { |row| row["employee_id"] }).to eq([ ready.id ])
      expect(data["recipients"].first).to include("masked_email" => "r••••@example.test", "wording" => "please_complete")
      reasons = data["excluded"].to_h { |row| [ row["employee_id"], row["reason"] ] }
      expect(reasons[no_email.id]).to eq("Add email first")
      expect(reasons[asked.id]).to start_with("Already asked on")

      start_batch(manager, [ ready.id, no_email.id, asked.id ])
      expect(response).to have_http_status(:accepted)
      expect(data["excluded"].map { |row| row["employee_id"] }).to contain_exactly(no_email.id, asked.id)
      perform_enqueued_jobs
      expect(EmployeeAccountLink.where(employee: no_email)).to be_empty
    end

    it "needs the sender's fresh second factor" do
      allow(MfaPolicy).to receive(:recently_verified_second_factor?).and_return(false)
      allow(MfaPolicy).to receive(:second_factor_enrolled?).and_return(true)
      start_batch(manager, workers(1).map(&:id))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")
      expect(OnboardingFormBatch.count).to eq(0)
    end

    it "replays a repeated request key and runs one batch at a time" do
      people = workers(3)
      key = SecureRandom.uuid
      start_batch(manager, people.first(2).map(&:id), key: key)
      first_id = data["id"]
      start_batch(manager, people.first(2).map(&:id), key: key)
      expect(response).to have_http_status(:ok)
      expect(data["id"]).to eq(first_id)

      start_batch(staff, [ people.last.id ])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq(OnboardingForms::Batch::ALREADY_RUNNING)
    end

    it "caps a company at 200 people a day", :guam_morning do
      4.times do |index|
        OnboardingFormBatch.create!(company: company, request_key: SecureRandom.uuid, status: "finished", started_by: staff,
          selected_count: 50, started_at: Time.current - index.minutes, finished_at: Time.current)
      end
      start_batch(manager, workers(1).map(&:id))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("0 more W-4 invites today")
    end

    it "cancels unsent rows and revokes the invites already sent" do
      people = workers(2)
      start_batch(manager, people.map(&:id))
      batch = OnboardingFormBatch.find(data["id"])
      batch.sends.order(:id).first.then do |send|
        OnboardingForms::W4Invite.call(employee: send.employee, actor: manager, batch_send: send, ignore_open_request: false)
      end

      post "#{base(manager)}/batches/#{batch.id}/cancel", headers: headers(manager), as: :json
      expect(response).to have_http_status(:ok)
      expect(data["status"]).to eq("cancelled")
      expect(data["counts"]).to include("revoked" => 1, "cancelled" => 1)
      expect(EmployeeAccountLink.find_by!(employee: people.first)).to be_revoked
      perform_enqueued_jobs
      expect(EmployeeAccountLink.where(employee: people.second)).to be_empty
    end

    it "doesn't call a send revoked when its person had already signed up" do
      people = workers(1)
      start_batch(manager, people.map(&:id))
      batch = OnboardingFormBatch.find(data["id"])
      send = batch.sends.first
      OnboardingForms::W4Invite.call(employee: send.employee, actor: manager, batch_send: send, ignore_open_request: false)
      allow_any_instance_of(EmployeeAccountLink).to receive(:invited?).and_return(false)
      allow_any_instance_of(EmployeeAccountLink).to receive(:active?).and_return(true)
      expect(EmployeeLinks::Close).not_to receive(:revoke!)

      post "#{base(manager)}/batches/#{batch.id}/cancel", headers: headers(manager), as: :json
      expect(response).to have_http_status(:ok)
      expect(send.reload).to have_attributes(status: "sent",
        message: "Already signed up when the batch was cancelled. Their app login stays.")
    end

    it "never leaves a failed revoke silent" do
      people = workers(1)
      start_batch(manager, people.map(&:id))
      batch = OnboardingFormBatch.find(data["id"])
      send = batch.sends.first
      OnboardingForms::W4Invite.call(employee: send.employee, actor: manager, batch_send: send, ignore_open_request: false)
      allow(OnboardingForms::Batch).to receive(:revoke_open_invite!).and_raise(EmployeeLinks::Forbidden, "Employee app access management required")
      # One try, so the cancel gives up at once (the sweep's retries have their own spec).
      stub_const("OnboardingForms::CancelRevocation::MAX_ATTEMPTS", 1)

      post "#{base(manager)}/batches/#{batch.id}/cancel", headers: headers(manager), as: :json
      expect(response).to have_http_status(:ok)
      expect(data["counts"]).to include("revoke_failed" => 1, "revoked" => 0)
      expect(send.reload).to have_attributes(status: "revoke_failed")
      expect(AuditLog.where(company_id: company.id, action: "onboarding_form#revoke_failed", record_id: send.id)).to exist

      get base(manager), headers: headers(manager)
      row = data["rows"].find { |item| item["employee_id"] == people.first.id }
      expect(row["request_line"]).to include("couldn't be revoked")

      # Once the manager revokes the link from the employee page, the warning is over.
      link = EmployeeAccountLink.find(send.reload.employee_account_link_id)
      EmployeeLinks::Revoke.call(link: link, actor: manager, reason: "Synthetic manual revoke")
      get base(manager), headers: headers(manager)
      expect(data["batch"]["counts"]).to include("revoke_failed" => 0, "revoked" => 1)
      expect(data["batch"]["results"].first).to include("status" => "revoked",
        "message" => "Invite closed after the batch was cancelled")
      row = data["rows"].find { |item| item["employee_id"] == people.first.id }
      expect(row["request_line"]).to start_with("Invite revoked")
    end

    it "never shows a client the staff-only reason for a batch staff started" do
      ready = create(:employee, company: company, email: "ready.worker@example.test")
      staff_address = create(:employee, company: company, email: "teammate@example.test")
      create(:user, company: company, role: :manager, email: "teammate@example.test")
      allow(EmployeeLinks::Invite).to receive(:call)
        .and_raise(EmployeeLinks::Error, "belongs to Pat Synthetic, a payroll manager login")

      start_batch(staff, [ ready.id, staff_address.id ])
      expect(response).to have_http_status(:accepted)
      perform_enqueued_jobs
      batch = OnboardingFormBatch.last
      expect(batch.exclusions.first).to include("reason" => EmployeeContactValidator::CLIENT_GENERIC_LOGIN_EMAIL_ERROR,
        "reason_code" => "staff_login", "staff_reason" => "Address belongs to a staff member or manager")
      expect(batch.sends.first).to have_attributes(status: "skipped", reason_code: "invite_refused",
        message: "This invite couldn't be sent. Ask Cornerstone why.")

      get base(manager), headers: headers(manager)
      shown = data["batch"].to_json + data["rows"].to_json
      expect(shown).not_to include("staff member")
      expect(shown).not_to include("Pat Synthetic")
      expect(data["batch"]["excluded"].first["reason"]).to eq(EmployeeContactValidator::CLIENT_GENERIC_LOGIN_EMAIL_ERROR)
      expect(data["batch"]["results"].first["message"]).to eq("This invite couldn't be sent. Ask Cornerstone why.")

      get base(staff), headers: headers(staff)
      expect(data["batch"]["excluded"].first["reason"]).to eq("Address belongs to a staff member or manager")
      expect(data["batch"]["results"].first["message"]).to include("Pat Synthetic")
      row = data["rows"].find { |item| item["employee_id"] == ready.id }
      expect(row["request_line"]).to include("Pat Synthetic")
    end

    it "shows a client 'Cornerstone' for a batch staff started" do
      start_batch(staff, workers(1).map(&:id))
      get base(manager), headers: headers(manager)
      expect(data["batch"]).to include("started_by" => "Cornerstone")
    end
  end

  describe "how a W-4 invite reaches each person" do
    let(:org_admin) { create(:user, company: company, organization: company.organization, role: :org_admin, clerk_id: "user_forms_route_admin") }

    def open_w4_link!
      W4CeremonyVersion.create!(company: company, version: "synthetic-approved", text: W4EmployeeSigning::DRAFT_TEXT,
        status: "approved", approved_at: 1.day.ago, approval_reference: "Synthetic test approval")
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with(W4GoLiveGates::DRT_REFERENCE_ENV).and_return("synthetic DRT answer")
      enable_w4_review!(company, org_admin)
    end

    it "says the app until the emailed link is open, then the link, in the rows and the bulk review" do
      worker = workers(1).first

      get base(manager), headers: headers(manager), as: :json
      expect(data["rows"].find { |row| row["employee_id"] == worker.id }["w4_route"]).to eq("app")

      open_w4_link!
      get base(manager), headers: headers(manager), as: :json
      expect(data["w4_link_enabled"]).to be(true)
      expect(data["rows"].find { |row| row["employee_id"] == worker.id }["w4_route"]).to eq("link")

      post "#{base(manager)}/preview", headers: headers(manager), params: { employee_ids: [ worker.id ] }, as: :json
      expect(response).to have_http_status(:ok)
      expect(data["recipients"].map { |row| row.slice("employee_id", "route") }).to eq([ { "employee_id" => worker.id, "route" => "link" } ])
    end

    it "keeps the route off W-9 rows" do
      contractor = create(:employee, :contractor, company: company, email: "tracker.route@example.test",
        ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)

      get base(manager), headers: headers(manager), as: :json
      expect(data["rows"].find { |row| row["employee_id"] == contractor.id }["w4_route"]).to be_nil
    end
  end

  describe "the company setting" do
    it "lets a client manager ask everyone for a new form, and preselects people with an election in effect" do
      employee = create(:employee, company: company, email: "redo@example.test")
      elect!(employee, source: "staff", signed_on: Date.new(2026, 1, 1))

      put "#{base(manager)}/settings", headers: headers(manager), params: { redo_all: true }, as: :json
      expect(response).to have_http_status(:ok)
      expect(data["redo_all"]).to be(true)

      get base(manager), headers: headers(manager)
      row = data["rows"].find { |item| item["employee_id"] == employee.id }
      expect(row).to include("redo_needed" => true, "default_selected" => true, "wording" => "redo_requested")
      expect(employee.reload.w4_election_on(Date.new(2026, 12, 21)).source).to eq("staff")
    end
  end

  describe "printing blank forms" do
    it "returns a cover sheet and one blank official W-9 per person" do
      people = [ create(:employee, :contractor, company: company), create(:employee, :contractor, company: company) ]
      get "#{base(manager)}/blank_forms", headers: headers(manager),
        params: { form: "w9", employee_ids: people.map(&:id).join(",") }
      expect(response).to have_http_status(:ok)
      expect(response.media_type).to eq("application/pdf")
      pages = PDF::Reader.new(StringIO.new(response.body)).pages
      form_pages = CombinePDF.parse(File.binread(W9FormEdition.current.template_path)).pages.size
      expect(pages.size).to eq(1 + (2 * form_pages))
      expect(pages.first.text).to include(people.first.display_name, "Form W-9")
    end
  end

  describe "the invite email" do
    let(:brand) { EmployeeEmails::Brand.for(company) }

    it "says current withholding stays the same for an optional or redo request, and opens the W-4" do
      optional = OnboardingForms::W4Request.new(wording: "optional_update", form_year: 2027, online_open: true)
      message = EmployeeLinks::InviteEmail.w4_message(brand, optional, url: "https://app.example.test/activate#token=x&next=w4",
        path: "sign_up", expires_at: nil)
      expect(message.subject).to eq("You can update your Form W-4")
      expect(message.paragraphs.join(" ")).to include("If you don't, your current withholding stays the same.",
        "The app opens your Form W-4 right after.")

      redo_request = OnboardingForms::W4Request.new(wording: "redo_requested", form_year: 2027, online_open: false)
      message = EmployeeLinks::InviteEmail.w4_message(brand, redo_request, url: "https://x.test", path: "sign_up", expires_at: nil)
      expect(message.subject).to eq("Please complete a new 2027 Form W-4")
      expect(message.paragraphs.join(" ")).to include("If you don't complete a new one, your current withholding stays the same.",
        "Online W-4 signing isn't open yet")
    end

    it "adds next=w4 to the invite link fragment only for a W-4 request" do
      allow(EmployeeLinks::AppUrl).to receive(:entry_url).and_return("https://app.example.test/activate")
      expect(EmployeeLinks::AppUrl.invite_url(company, path: "sign_up", secret: "abc", next_page: "w4"))
        .to eq("https://app.example.test/activate#token=abc&next=w4")
      expect(EmployeeLinks::AppUrl.invite_url(company, path: "sign_up", secret: "abc"))
        .to eq("https://app.example.test/activate#token=abc")
      expect(EmployeeLinks::AppUrl.invite_url(company, path: "sign_up", secret: "abc", next_page: "evil"))
        .to eq("https://app.example.test/activate#token=abc")
    end
  end
end
