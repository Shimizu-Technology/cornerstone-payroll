# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Staff module switches", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "org_admin") }
  let(:path) { "/api/v1/admin/companies/#{company.id}/module_switches" }
  let(:key) { "hr.checklists" }
  let(:headers) { { "X-Company-Id" => company.id.to_s } }

  def sign_in(user)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(user.id)
  end

  def toggle_module(request_headers: headers, **attributes)
    patch path, params: { key: key }.merge(attributes), headers: request_headers, as: :json
  end

  def module_status
    response.parsed_body.fetch("modules").find { |item| item.fetch("key") == key }
  end

  describe "scheduled loan deductions (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md R2-N4)" do
    let(:key) { LoanSchedules::SCHEDULE_KEY }

    it "shows and enforces the same confirmed-schedule blocker, with a not-usable-yet note" do
      sign_in(actor)
      get path, headers: headers
      expect(module_status).to include("on" => false, "activation_blocker" => ModuleSwitch::LOAN_SCHEDULES_PAY_SCHEDULE_BLOCKER,
        "required_checks" => ModuleSwitch::CHECKS.fetch(key),
        "note" => "Not usable yet: screens and calculations arrive in follow-up releases.")

      checks = ModuleSwitch::CHECKS.fetch(key).transform_values { "Verified on a synthetic company" }
      expect { toggle_module(on: true, expected_id: nil, checks: checks) }.not_to change(CompanyModuleSwitch, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq(ModuleSwitch::LOAN_SCHEDULES_PAY_SCHEDULE_BLOCKER)

      create(:company_pay_schedule, company: company, confirmed_by: actor, effective_on: Date.new(2024, 1, 1))
      get path, headers: headers
      expect(module_status).to include("activation_blocker" => nil)
      toggle_module(on: true, expected_id: nil, checks: checks)
      expect(response).to have_http_status(:ok)
      expect(ModuleSwitch.on?(company, key)).to be(true)
    end
  end

  it "reports every key off without creating switch or configuration rows" do
    sign_in(actor)
    expect { get path, headers: headers }.not_to change(CompanyModuleSwitch, :count)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("modules").pluck("key")).to eq(ModuleSwitch::KEYS)
    expect(response.parsed_body.fetch("modules").pluck("on").uniq).to eq([ false ])
    expect(response.headers.fetch("Cache-Control")).to include("no-store")
  end

  it "says which modules aren't available yet because only demo companies can use them" do
    sign_in(actor)
    waiting = -> { response.parsed_body.fetch("modules").select { |item| item.fetch("not_available_yet") }.pluck("key") }
    get path, headers: headers
    expect(waiting.call).to match_array(ModuleSwitch::DEMO_ONLY_KEYS)

    allow_any_instance_of(Company).to receive(:demo?).and_return(true)
    get path, headers: headers
    expect(waiting.call).to be_empty
  end

  it "never says a practice copy is waiting for a release" do
    practice = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
    sign_in(actor)
    get "/api/v1/admin/companies/#{practice.id}/module_switches", headers: { "X-Company-Id" => practice.id.to_s }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["practice_copy"]).to be(true)
    expect(response.parsed_body["modules"].pluck("not_available_yet").uniq).to eq([ false ])
  end

  it "toggles immediately alongside scheduled pay settings and rejects a stale second edit" do
    profile = ClientOperatingProfile.create!(company: company, effective_on: PayrollBusinessClock.today + 30,
      version: 1, offering: "payroll_service", hours_source: "manual", reason: "Scheduled pay setup")
    profile_snapshot = profile.attributes
    sign_in(actor)

    expect { toggle_module(on: true, expected_id: nil) }.to change(CompanyModuleSwitch, :count).by(1)
    expect(response).to have_http_status(:ok), response.body
    expect(module_status).to include("on" => true)
    activation_id = module_status.fetch("latest_id")

    expect { toggle_module(on: true, expected_id: nil) }.not_to change(CompanyModuleSwitch, :count)
    expect(response).to have_http_status(:conflict)

    toggle_module(on: false, expected_id: activation_id, reason: "Pause rollout")
    expect(response).to have_http_status(:ok)
    expect(module_status).to include("on" => false)
    expect(module_status.fetch("history").pluck("on")).to eq([ false, true ])
    expect(ClientOperatingProfile.where(company: company).map(&:attributes)).to eq([ profile_snapshot ])
    expect(AuditLog.where(record_type: "CompanyModuleSwitch", company: company).pluck(:event_category)).to eq(%w[configuration configuration])
  end

  it "returns 404 for an inaccessible or mismatched route company with the guard in raise mode" do
    sign_in(actor)
    foreign = create(:company)
    foreign_path = "/api/v1/admin/companies/#{foreign.id}/module_switches"

    get foreign_path, headers: headers
    expect(response).to have_http_status(:not_found)
    patch foreign_path, params: { key: key, on: true, expected_id: nil }, headers: headers, as: :json
    expect(response).to have_http_status(:not_found)
    get foreign_path, headers: { "X-Company-Id" => foreign.id.to_s }
    expect(response).to have_http_status(:not_found)
  end

  it "records a supplied catch-up date on the task-seeding activation" do
    sign_in(actor)
    date = PayrollBusinessClock.today - 60

    toggle_module(on: true, expected_id: nil, checks: {}, catch_up_from: date.iso8601)

    expect(response).to have_http_status(:ok), response.body
    expect(module_status.fetch("history").first).to include("catch_up_from" => date.iso8601)
    expect(CompanyModuleSwitch.find(module_status.fetch("latest_id")).catch_up_from).to eq(date)
  end

  it "records readiness results submitted in the request" do
    sign_in(actor)
    module_key = "payroll.remittance_recording"
    toggle_module(key: module_key, on: true, expected_id: nil, checks: { payer: "  Example employer  " })

    expect(response).to have_http_status(:ok), response.body
    activation = CompanyModuleSwitch.find_by!(company: company, key: module_key)
    expect(activation.checks).to contain_exactly(include("key" => "payer", "result" => "Example employer"))
  end

  it "blocks turning on hr.credentials until an active credential type exists and verifies on the server" do
    sign_in(actor)
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: actor, expected_id: nil)

    get path, headers: headers
    expect(response).to have_http_status(:ok)
    cred_module = response.parsed_body.fetch("modules").find { |item| item.fetch("key") == "hr.credentials" }
    expect(cred_module).to include(
      "on" => false,
      "required_checks" => {},
      "activation_blocker" => ModuleSwitch::CREDENTIALS_BLOCKER
    )

    # Attempting to bypass with a typed attestation is refused on the server.
    expect do
      toggle_module(key: "hr.credentials", on: true, expected_id: nil, checks: { credential_type: "Typed attestation" })
    end.not_to change(CompanyModuleSwitch, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to eq(ModuleSwitch::CREDENTIALS_BLOCKER)

    # Creating an active credential type while off clears the blocker and allows server-verified turn-on.
    cred_type = EmployeeCredentials::Manager.create_type!(
      company: company, actor: actor, attrs: { name: "DPHSS Ordinary Health Certificate" }
    )
    get path, headers: headers
    expect(response).to have_http_status(:ok)
    cred_module = response.parsed_body.fetch("modules").find { |item| item.fetch("key") == "hr.credentials" }
    expect(cred_module).to include("on" => false, "activation_blocker" => nil, "required_checks" => {})

    expect do
      toggle_module(key: "hr.credentials", on: true, expected_id: nil, checks: {})
    end.to change(CompanyModuleSwitch.where(company: company, key: "hr.credentials"), :count).by(1)
    expect(response).to have_http_status(:ok), response.body
    activation = CompanyModuleSwitch.open.find_by!(company: company, key: "hr.credentials")
    expect(activation.checks).to contain_exactly(include(
      "key" => "credential_type",
      "credential_type_ids" => [ cred_type.id ]
    ))
  end

  it "counts notifications skipped because their activation closed" do
    activation = ModuleSwitch.turn_on!(company, key, actor: actor, expected_id: nil)
    event = PortalNotificationEvent.create!(organization: company.organization, company: company, module_switch: activation,
      subject: company, event_type: "admin_override", category: "admin_override_staff", recipient_status: "recipients",
      dedupe_key: "module-switch-request", occurred_at: Time.current)
    ModuleSwitch.turn_off!(company, key, actor: actor, expected_id: activation.id, reason: "Pause rollout")
    event.deliveries.create!(company: company, recipient_key: "example-recipient", channel: "email", delivery_mode: "immediate",
      status: "skipped", skip_reason: "module_switched_off", deliver_after: Time.current)
    sign_in(actor)

    get path, headers: headers

    expect(response).to have_http_status(:ok), response.body
    expect(module_status.fetch("missed_notifications")).to eq(1)
  end

  it "keeps remittance queue activation scoped to the selected client" do
    other = create(:company, organization: company.organization)
    parent = "payroll.remittance_estimates"
    schedule = create(:company_pay_schedule, company: company, confirmed_by: actor)
    checks = { "pay_schedule" => schedule.id, "counting_rule" => "Confirmed in rehearsal", "earlier_terms" => {} }
    ModuleSwitch.turn_on!(company, parent, actor: actor, expected_id: nil, checks: checks)
    ModuleSwitch.turn_on!(company, "payroll.remittance_queue", actor: actor, expected_id: nil)
    sign_in(actor)

    [ company, other ].each do |client|
      get "/api/v1/admin/companies/#{client.id}/module_switches", headers: { "X-Company-Id" => client.id.to_s }
      expect(response).to have_http_status(:ok)
      item = response.parsed_body.fetch("modules").find { |row| row.fetch("key") == "payroll.remittance_queue" }
      expect(item.fetch("on")).to eq(client == company)
    end
  end

  it "preserves the legacy due-date write and audit when the queue is off and a reason is supplied" do
    sign_in(actor)
    period = create(:pay_period, :committed, company: company)
    worker = create(:employee, company: company)
    create(:payroll_item, pay_period: period, company: company, employee: worker, withholding_tax: 100)
    PayrollLiabilityPostingService.post!(pay_period: period, actor: actor)

    result = [ {}, { reason: "Example future metadata" } ].map do |extras|
      snapshot = nil
      PayrollLiabilityObligationDueDate.transaction(requires_new: true) do
        post "/api/v1/admin/payroll_liability_center/due_date", headers: headers, params: {
          payroll_liability_obligation: {
            pay_period_id: period.id, authority: PayrollLiabilityPostingService::GUAM_DRT, due_date: "2024-02-02"
          }.merge(extras)
        }, as: :json
        expect(response).to have_http_status(:ok)
        audit = AuditLog.where(action: "payroll_liability_obligation_due_dates#updated", company: company).sole
        saved = PayrollLiabilityObligationDueDate.find_by!(pay_period: period)
        snapshot = [ response.parsed_body, saved.attributes.except("id", "created_at", "updated_at"), audit.metadata.except("record_changes") ]
        raise ActiveRecord::Rollback
      end
      snapshot
    end
    expect(result.first).to eq(result.last)
  end

  it "lets payroll staff read but denies writes, including with delegated client management" do
    manager = create(:user, company: company, role: "manager")
    accountant = create(:user, role: "accountant", company: create(:company, organization: company.organization))
    create(:company_assignment, company: company, user: accountant, client_management: true, granted_by: actor)
    expect(StaffRolePolicy.allowed?(accountant, :manage_client_configuration, company: company)).to be(true)

    [ manager, accountant ].each do |user|
      sign_in(user)
      get path, headers: headers
      expect(response).to have_http_status(:ok)
      expect(ModuleSwitch.allowed?(user, company)).to be(false)
      toggle_module(on: true, expected_id: nil)
      expect(response).to have_http_status(:forbidden)
    end
    expect(CompanyModuleSwitch.where(company: company)).to be_empty
  end

  it "denies clients both entry points" do
    client = create(:user, :with_client_assignment, company: company, role: "client")
    sign_in(client)
    get path, headers: headers
    expect(response).to have_http_status(:forbidden)
    toggle_module(on: true, expected_id: nil)
    expect(response).to have_http_status(:forbidden)
    expect(CompanyModuleSwitch.where(company: company)).to be_empty
  end

  it "denies writes in an active view-only support session" do
    staff = create(:user, company: company, role: "super_admin", clerk_id: "module_switch_reviewer", view_as_allowed: true)
    client = create(:user, :with_client_assignment, company: company, role: "client")
    staff_headers = bearer(staff.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge(headers)
    post "/api/v1/auth/view_as", headers: staff_headers, params: {
      target_type: "client", target_id: client.id, reason: "Review the synthetic client experience."
    }, as: :json
    expect(response).to have_http_status(:created), response.body
    expect(ViewAsGrant.find_by!(staff_user: staff)).to be_open
    support_headers = staff_headers.merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))

    expect { toggle_module(request_headers: support_headers, on: true, expected_id: nil) }.not_to change(CompanyModuleSwitch, :count)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("view_as_read_only")
  end

  it "checks test workspace readiness for the route company without a header" do
    practice = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "pending")
    sign_in(actor)

    get "/api/v1/admin/companies/#{practice.id}/module_switches"
    expect(response).to have_http_status(:conflict), response.body
  end

  it "rejects module keys through the operating-profile editor" do
    sign_in(actor)
    patch "/api/v1/admin/companies/#{company.id}/operating_profile", headers: headers, params: {
      effective_on: PayrollBusinessClock.today.iso8601, reason: "Change module", lock_version: 0, changes: { key => true }
    }, as: :json

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("Unknown operating profile setting")
    expect(CompanyModuleSwitch.where(company: company)).to be_empty
  end

  describe "turning on Digital W-4" do
    let(:admin) { create(:user, company: company, role: "org_admin", clerk_id: "user_w4_admin") }
    let(:key) { "hr.w4_digital" }
    let(:checks) { { staff_script: "Walkthrough passed" } }

    def token_headers(**claims)
      headers.merge(bearer(admin.clerk_id, **claims))
    end

    def turn_on_digital(**claims)
      toggle_module(request_headers: token_headers(**claims), on: true, expected_id: nil, checks: checks)
    end

    before { ModuleSwitch.turn_on!(company, "hr.w4_summary", actor: admin, expected_id: nil) }

    it "lists the switch under the paper W-4 summary with its check and step-up flag" do
      get path, headers: token_headers

      expect(response).to have_http_status(:ok), response.body
      expect(module_status).to include(
        "label" => "Digital W-4", "on" => false, "parent_label" => "Paper W-4 summary", "parent_on" => true,
        "required_checks" => { "staff_script" => "Staff paper W-4 and exempt walkthrough passed for this client" },
        "activation_blocker" => nil, "second_factor_required" => true,
        "note" => nil
      )
      other = response.parsed_body.fetch("modules").find { |item| item.fetch("key") == "hr.w4_summary" }
      expect(other).to include("note" => nil, "second_factor_required" => false)
    end

    it "sends an admin with no second factor to enrollment" do
      expect { turn_on_digital(fva: [ 0, -1 ]) }.not_to change(CompanyModuleSwitch, :count)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq(
        "error" => "Set up two-step sign-in on your own account before turning on Digital W-4.",
        "code" => "mfa_enrollment_required"
      )
    end

    it "asks an enrolled admin for a second factor, never a first factor, while REQUIRE_MFA is off" do
      expect(MfaPolicy.enabled?).to be(false)
      expected = {
        "clerk_error" => {
          "type" => "forbidden", "reason" => "reverification-error",
          "metadata" => { "reverification" => { "level" => "second_factor", "afterMinutes" => 10 } }
        }
      }

      [ [ 0, -1 ], [ 0, 10 ] ].each do |fva|
        expect { turn_on_digital(fva: fva, two_factor_enabled: true) }.not_to change(CompanyModuleSwitch, :count)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).to eq(expected)
      end
    end

    it "refuses a Clerk impersonation session" do
      turn_on_digital(fva: [ 0, 0 ], two_factor_enabled: true, act: { sub: "user_support" })

      expect(response).to have_http_status(:forbidden)
      # The support-session list refuses every switch change before the
      # controller's own Digital W-4 check runs.
      expect(response.parsed_body).to eq("error" => SupportSessionRefusal::ACCESS_MESSAGE, "code" => "impersonated")
      expect(CompanyModuleSwitch.where(company: company, key: key)).to be_empty
    end

    it "turns on with a fresh second factor and records the staff check" do
      turn_on_digital(fva: [ 30, 0 ], two_factor_enabled: true)

      expect(response).to have_http_status(:ok), response.body
      expect(module_status).to include("on" => true)
      expect(CompanyModuleSwitch.open.find_by!(company: company, key: key).checks)
        .to contain_exactly(include("key" => "staff_script", "result" => "Walkthrough passed"))
    end

    it "reports a stale or invalid request before asking for a second factor" do
      toggle_module(request_headers: token_headers, on: true, expected_id: 123, checks: checks)
      expect(response).to have_http_status(:conflict)

      toggle_module(request_headers: token_headers, on: true, expected_id: nil, checks: {})
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("readiness check")
    end

    it "leaves other keys' turn-on free of the step-up" do
      toggle_module(request_headers: token_headers, key: "hr.checklists", on: true, expected_id: nil)

      expect(response).to have_http_status(:ok), response.body
    end
  end

  describe "turning on Signed paper form uploads" do
    let(:admin) { create(:user, company: company, role: "org_admin", clerk_id: "user_uploads_admin") }
    let(:key) { "hr.signed_form_uploads" }
    let(:checks) do
      {
        upload_walkthrough: "Demo upload walkthrough passed",
        r2_private_bucket: "No r2.dev or custom-domain public access on production bucket",
        r2_no_overwrite_412: "Second PUT to same key returned 412 on staging R2"
      }
    end

    def token_headers(**claims)
      headers.merge(bearer(admin.clerk_id, **claims))
    end

    it "lists hr.signed_form_uploads as default-off, parentless, with step-up and walkthrough checks" do
      get path, headers: token_headers

      expect(response).to have_http_status(:ok), response.body
      expect(module_status).to include(
        "label" => "Signed paper form uploads",
        "on" => false,
        "parent_label" => nil,
        "parent_on" => true,
        "required_checks" => {
          "upload_walkthrough" => "Signed paper form upload, download, private-bucket and role-restriction walkthrough passed for this client",
          "r2_private_bucket" => "Production bucket has no r2.dev or custom-domain public access",
          "r2_no_overwrite_412" => "A second PUT to the same key on staging R2 returns 412"
        },
        "second_factor_required" => true
      )
    end

    it "requires a fresh second factor and turns on cleanly when verified" do
      toggle_module(request_headers: token_headers(fva: [ 0, -1 ], two_factor_enabled: true),
        on: true, expected_id: nil, checks: checks)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")

      toggle_module(request_headers: token_headers(fva: [ 10, 0 ], two_factor_enabled: true),
        on: true, expected_id: nil, checks: checks)
      expect(response).to have_http_status(:ok), response.body
      expect(module_status).to include("on" => true)
    end
  end

  # docs/TIMEKEEPING_PHONE_CLOCK_GA.md: Phone clock is generally available, off
  # by default, and a real company turns it on only once every gate holds.
  describe "timekeeping.phone_clock go-live gates" do
    let(:admin) { create(:user, company: company, role: "org_admin", clerk_id: "user_phone_clock_admin") }
    let(:key) { "timekeeping.phone_clock" }
    let(:checks) { ModuleSwitch::CHECKS.fetch(key).transform_values { "Verified on a synthetic company" } }

    def token_headers(**claims)
      headers.merge(bearer(admin.clerk_id, **claims))
    end

    def approve!
      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: admin,
        expected_version: Timekeeping::PolicySettings.for(company).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
    end

    it "lists Phone clock as default-off for a real company with its readiness checks and step-up flag, and no demo-only blocker" do
      get path, headers: token_headers
      expect(response).to have_http_status(:ok), response.body
      expect(module_status).to include(
        "key" => key,
        "label" => "Phone clock",
        "on" => false,
        "required_checks" => ModuleSwitch::CHECKS.fetch(key),
        "second_factor_required" => true,
        "activation_blocker" => Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER
      )
      expect(ModuleSwitch::DEMO_ONLY_KEYS).not_to include(key)
    end

    it "blocks status and PATCH until the current wording revision is approved, and again when the revision changes" do
      get path, headers: token_headers
      expect(module_status).to include("activation_blocker" => Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)
      expect { toggle_module(request_headers: token_headers(fva: [ 0, 0 ], two_factor_enabled: true), on: true, expected_id: nil, checks: checks) }
        .not_to change(CompanyModuleSwitch, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq(Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)

      approve!
      get path, headers: token_headers
      expect(module_status).to include("activation_blocker" => nil)

      stub_const("Timekeeping::PolicySettings::KIOSK_WORDING_REVISION", "a-later-revision")
      get path, headers: token_headers
      expect(module_status).to include("activation_blocker" => Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)
      expect { toggle_module(request_headers: token_headers(fva: [ 0, 0 ], two_factor_enabled: true), on: true, expected_id: nil, checks: checks) }
        .not_to change(CompanyModuleSwitch, :count)
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "blocks status and PATCH with the single-clock blocker while an external time source is active, then the AIRE blocker once it is off" do
      approve!
      source = create(:time_tracking_source, company: company, source_type: "aire_services")

      get path, headers: token_headers
      expect(module_status).to include("on" => false, "activation_blocker" => ModuleSwitch::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
      expect { toggle_module(request_headers: token_headers(fva: [ 0, 0 ], two_factor_enabled: true), on: true, expected_id: nil, checks: checks) }
        .not_to change(CompanyModuleSwitch, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq(ModuleSwitch::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)

      # W-F PR 4: a deactivated AIRE source still blocks until converted
      # history is kept apart from clock time (W-F PR 5).
      allow(Timekeeping::GoLiveGuard).to receive(:converted_history_excluded?).and_return(false)
      source.update!(active: false)
      get path, headers: token_headers
      expect(module_status).to include("activation_blocker" => Timekeeping::GoLiveGuard::AIRE_MESSAGE, "activation_blocker_runs" => [])
    end

    it "shows and enforces the earlier-payroll blocker while a committed run has no time seal, and clears it once sealed" do
      approve!
      period = create(:pay_period, company: company, status: "committed", committed_at: Time.current,
        start_date: Date.new(2026, 10, 25), end_date: Date.new(2026, 11, 7), pay_date: Date.new(2026, 11, 13))
      blocker = Timekeeping::GoLiveGuard.blocker(company)
      expect(blocker).to include("regular payroll paid Nov 13, 2026 (committed)")

      get path, headers: token_headers
      expect(module_status).to include("on" => false, "activation_blocker" => blocker)
      expect { toggle_module(request_headers: token_headers(fva: [ 0, 0 ], two_factor_enabled: true), on: true, expected_id: nil, checks: checks) }
        .not_to change(CompanyModuleSwitch, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq(blocker)
      get path, headers: token_headers
      expect(module_status["activation_blocker_runs"]).to eq([ { "id" => period.id, "label" => "regular payroll paid Nov 13, 2026 (committed)" } ])

      PayrollSourceSeal.create!(company_id: company.id, pay_period_id: period.id, stage: "commit", payable_revision_digest: "a" * 64,
        source_digest: "a" * 64, spanning_started_on: period.start_date, spanning_ended_on: period.end_date,
        material_ended_on: period.end_date, sealed_at: Time.current, evidence: {})
      get path, headers: token_headers
      expect(module_status).to include("activation_blocker" => nil, "activation_blocker_runs" => [])
    end

    it "warns, without blocking, when a committed or approved run covers today or later" do
      approve!
      get path, headers: token_headers
      expect(module_status).to include("activation_blocker" => nil, "activation_warnings" => [])

      today = PayrollBusinessClock.today
      period = create(:pay_period, company: company, status: "committed", committed_at: Time.current,
        start_date: today - 3, end_date: today + 10, pay_date: today + 13)
      PayrollSourceSeal.create!(company_id: company.id, pay_period_id: period.id, stage: "commit", payable_revision_digest: "a" * 64,
        source_digest: "a" * 64, spanning_started_on: period.start_date, spanning_ended_on: period.end_date,
        material_ended_on: period.end_date, sealed_at: Time.current, evidence: {})
      get path, headers: token_headers
      expect(module_status).to include("activation_blocker" => nil,
        "activation_warnings" => [ Timekeeping::GoLiveGuard::COVERED_DATES_WARNING ])
    end

    it "asks for the readiness results, then a fresh second factor, and records the checks when it turns on" do
      approve!

      toggle_module(request_headers: token_headers(fva: [ 0, 0 ], two_factor_enabled: true), on: true, expected_id: nil, checks: {})
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("readiness check")

      toggle_module(request_headers: token_headers(fva: [ 0, -1 ], two_factor_enabled: true), on: true, expected_id: nil, checks: checks)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")
      expect(CompanyModuleSwitch.where(company: company, key: key)).to be_empty

      toggle_module(request_headers: token_headers(fva: [ 0, 0 ], two_factor_enabled: true), on: true, expected_id: nil, checks: checks)
      expect(response).to have_http_status(:ok), response.body
      expect(module_status).to include("on" => true)
      expect(CompanyModuleSwitch.open.find_by!(company: company, key: key).checks.map { |check| check["key"] })
        .to match_array(%w[workweek_and_breaks walkthrough])
    end

    it "lets a demo company turn it on without the wording approval" do
      demo = create(:company,
        organization: company.organization,
        name: "Phone Clock Demo Co",
        payroll_environment: "live",
        demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "phone-clock-demo" })
      demo_admin = create(:user, company: demo, organization: company.organization, role: "org_admin", clerk_id: "user_phone_clock_demo_admin")
      demo_path = "/api/v1/admin/companies/#{demo.id}/module_switches"
      demo_headers = { "X-Company-Id" => demo.id.to_s }

      demo_headers = demo_headers.merge(bearer(demo_admin.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true))

      get demo_path, headers: demo_headers
      expect(response).to have_http_status(:ok), response.body
      demo_item = response.parsed_body.fetch("modules").find { |item| item.fetch("key") == key }
      expect(demo_item).to include("on" => false, "activation_blocker" => nil)

      patch demo_path, params: { key: key, on: true, expected_id: nil, checks: checks }, headers: demo_headers, as: :json
      expect(response).to have_http_status(:ok), response.body
      demo_item = response.parsed_body.fetch("modules").find { |item| item.fetch("key") == key }
      expect(demo_item).to include("on" => true)
    end
  end

  [ ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, ModuleSwitch::REGISTER_IMPORT_KEY ].each do |new_shape_key|
    describe "turning on #{new_shape_key}" do
      let(:key) { new_shape_key }

      it "allows live companies and refuses legacy-shape demos on turn-on while still allowing turn-off" do
        expect(ModuleSwitch::NEW_SHAPE_DEMO_ONLY_KEYS).to include(key)
        sign_in(actor)

        # Live company toggles on and off cleanly.
        toggle_module(on: true, expected_id: nil)
        expect(response).to have_http_status(:ok), response.body
        expect(module_status).to include("on" => true)
        live_id = module_status.fetch("latest_id")

        toggle_module(on: false, expected_id: live_id, reason: "Pause live rollout")
        expect(response).to have_http_status(:ok), response.body
        expect(module_status).to include("on" => false)

        # Legacy-shape demo is refused on turn-on (403), writes no switch row.
        legacy_demo = create(:company,
          organization: company.organization,
          name: "Legacy Switch Demo Co",
          payroll_environment: "migration_rehearsal",
          test_workspace_purpose: "demo",
          migration_rehearsal_status: "ready",
          demo: false,
          test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "legacy-switch-demo" })
        legacy_path = "/api/v1/admin/companies/#{legacy_demo.id}/module_switches"
        legacy_headers = { "X-Company-Id" => legacy_demo.id.to_s }
        actor.reload

        # Status reports the legacy demo as not ready rather than ready to turn on.
        legacy_status = lambda do
          get legacy_path, headers: legacy_headers
          expect(response).to have_http_status(:ok), response.body
          response.parsed_body.fetch("modules").find { |item| item.fetch("key") == key }
        end
        expect(legacy_status.call).to include("on" => false, "combined_status" => "entitled_off_readiness_pending",
          "activation_blocker" => ModuleSwitch::NEW_SHAPE_DEMO_ONLY_ACTIVATION_ERROR)

        expect do
          patch legacy_path, params: { key: key, on: true, expected_id: nil }, headers: legacy_headers, as: :json
        end.not_to change(CompanyModuleSwitch.where(company: legacy_demo), :count)
        expect(response).to have_http_status(:forbidden), response.body
        expect(response.parsed_body.fetch("error")).to include("new-shape demo company")

        # An already-open activation on a legacy-shape demo can still be turned off via PATCH.
        existing = CompanyModuleSwitch.create!(company: legacy_demo, key: key, turned_on_at: Time.current, turned_on_by: actor)
        expect(legacy_status.call).to include("on" => true, "combined_status" => "active")
        patch legacy_path,
          params: { key: key, on: false, expected_id: existing.id, reason: "Close pre-existing activation" },
          headers: legacy_headers,
          as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(existing.reload).not_to be_open
      end
    end
  end
end
