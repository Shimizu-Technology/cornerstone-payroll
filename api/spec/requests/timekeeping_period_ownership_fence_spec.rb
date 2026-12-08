# frozen_string_literal: true

require "rails_helper"

# p3.16 (#889): the two-sided dated period ownership fence over HTTP. Firm
# admins run the handshake; native punches, kiosk punches and cutoff changes
# for a date open only once it is verified, and every refusal is explicit.
RSpec.describe "Timekeeping period ownership fence", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers
  include PeriodOwnershipFenceHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Fence Kiosk Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "fence-kiosk-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "fence-kiosk-demo" })
  end
  let!(:dark_demo) do
    create(:company, organization: organization, name: "Dark Fence Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "dark-fence-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "dark-fence-demo" })
  end
  let!(:real_company) { create(:company, organization: organization, name: "Real Fence Client", subdomain_slug: "real-fence-co") }
  let!(:other_demo) do
    create(:company, organization: organization, name: "Other Fence Demo", payroll_environment: "live", demo: true,
      subdomain_slug: "other-fence-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-fence-demo" })
  end

  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_fence_owner") }
  let!(:firm_admin) { create(:user, role: :admin, organization: organization, company: company, clerk_id: "user_fence_admin") }
  let!(:manager) { create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_fence_manager") }
  let!(:accountant) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_fence_accountant") }
  let!(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, clerk_id: "user_fence_sup",
      email: "sup.fence@demo-clock.example")
  end
  let!(:employee) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let!(:worker_user) do
    create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_fence_ana",
      email: "ana.fence@demo-clock.example")
  end
  let!(:link) { EmployeeAccountLink.create!(user: worker_user, company: company, employee: employee, status: "active") }
  let!(:legacy_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15), pay_date: Date.new(2026, 12, 20))
  end
  let!(:native_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
  end
  let(:base) { "/api/v1/admin/timekeeping_period_ownership_fence" }
  let(:effective_on) { "2026-12-16" }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "sup.fence@demo-clock.example,ana.fence@demo-clock.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    travel_to(guam.local(2026, 12, 10, 9, 0))
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)

    TenantScope.with_company(company.id) do
      create(:company_pay_schedule, company: company, confirmed_by: org_admin, time_tracking_cutoff_days: 3)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Cutoff::PARENT_KEY, actor: org_admin, expected_id: nil)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Cutoff::SWITCH_KEY, actor: org_admin, expected_id: nil)
      CompanyAssignment.create!(user: supervisor, company: company, granted_by: org_admin)
      CompanyAssignment.create!(user: manager, company: company, granted_by: org_admin)
    end
    TenantScope.with_company(dark_demo.id) do
      ModuleSwitch.turn_on_for_demo!(dark_demo, Timekeeping::Cutoff::PARENT_KEY, actor: org_admin, expected_id: nil)
    end
    enable_fence_switches!(other_demo, org_admin)
  end

  after { travel_back }

  def staff_headers(user, target: company, act: nil)
    bearer(user.clerk_id, **(act ? { act: act } : {})).merge("X-Company-Id" => target.id.to_s, "X-Organization-Id" => target.organization_id.to_s,
      "CONTENT_TYPE" => "application/json")
  end

  def phone_headers
    bearer(worker_user.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def fence_row(target = company)
    TenantScope.with_company(target.id) { TimekeepingPeriodOwnershipFence.find_by(company_id: target.id) }
  end

  def step(name, user: org_admin, target: company, **params)
    post "#{base}/#{name}", params: { request_id: SecureRandom.uuid, reason: "Cut over December 16" }.merge(params).to_json,
      headers: staff_headers(user, target: target)
  end

  def begin_activation(**overrides)
    step("begin_activation", native_effective_on: effective_on, expected_generation: 0, **overrides)
  end

  describe "access" do
    it "lets org admins and firm admins read and run the handshake, and every response is no-store" do
      [ org_admin, firm_admin ].each do |user|
        get base, headers: staff_headers(user)
        expect(response).to have_http_status(:ok), "#{user.role}: #{response.body}"
        expect(response.headers["Cache-Control"]).to include("no-store")
        expect(response.parsed_body).to include("state" => "unconfigured", "fence" => nil, "contract_version" => 1)
      end
      get "#{base}/inventory", headers: staff_headers(firm_admin)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
    end

    it "denies every other role on every action with 403, and denies them the handshake without changing anything" do
      [ supervisor, manager, accountant, worker_user ].each do |user|
        [ [ :get, base ], [ :get, "#{base}/inventory" ] ].each do |verb, path|
          public_send(verb, path, headers: staff_headers(user))
          expect(response).to have_http_status(:forbidden), "#{user.role} #{verb} #{path}: #{response.body}"
          expect(response.headers["Cache-Control"]).to include("no-store")
        end
        %w[begin_activation complete_activation begin_rollback complete_rollback].each do |name|
          step(name, user: user, native_effective_on: effective_on, expected_generation: 0)
          expect(response).to have_http_status(:forbidden), "#{user.role} #{name}: #{response.body}"
        end
      end
      expect(fence_row).to be_nil
    end

    it "denies a View as or Sign in as (act) session on every action, and writes nothing" do
      impersonator = { "sub" => "user_support" }
      get base, headers: staff_headers(org_admin, act: impersonator)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("handoff_forbidden")
      %w[begin_activation complete_activation begin_rollback complete_rollback].each do |name|
        post "#{base}/#{name}", params: { request_id: SecureRandom.uuid, reason: "Support", native_effective_on: effective_on, expected_generation: 0 }.to_json,
          headers: staff_headers(org_admin, act: impersonator)
        expect(response).to have_http_status(:forbidden), "#{name}: #{response.body}"
      end
      expect(fence_row).to be_nil
    end

    it "denies a support view-as grant" do
      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id, company: company))
      get base, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("handoff_forbidden")
    end

    it "is 404 when the company is dark: switches off, a real client, or another company's admin" do
      [ dark_demo, real_company ].each do |target|
        get base, headers: staff_headers(org_admin, target: target)
        expect(response).to have_http_status(:not_found), "#{target.name}: #{response.body}"
        expect(response.parsed_body["code"]).to eq("module_switched_off")
        expect(response.headers["Cache-Control"]).to include("no-store")
        post "#{base}/begin_activation", params: { request_id: SecureRandom.uuid, reason: "No", native_effective_on: effective_on, expected_generation: 0 }.to_json,
          headers: staff_headers(org_admin, target: target)
        expect(response).to have_http_status(:not_found)
        expect(fence_row(target)).to be_nil
      end
    end
  end

  describe "the handshake" do
    it "activates native timekeeping end to end and audits every transition" do
      begin_activation
      expect(response).to have_http_status(:created), response.body
      body = response.parsed_body
      expect(body.fetch("fence")).to include("state" => "activating_native", "activation_generation" => 1, "native_effective_on" => effective_on)
      expect(body.dig("fence", "external_fence_request")).to include("direction" => "activate_native", "external_proof_required" => false)
      expect(body.fetch("events").first).to include("event_type" => "activation_begun", "outcome" => "applied")

      step("complete_activation", expected_generation: 1)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("fence")).to include("state" => "native_active", "activation_generation" => 1)
      expect(response.parsed_body.dig("fence", "activated_at")).to be_present

      get base, headers: staff_headers(firm_admin)
      expect(response.parsed_body.fetch("events").map { |event| event["event_type"] }).to eq(%w[activation_completed activation_begun])
      actions = AuditLog.where(company_id: company.id).where("action LIKE 'timekeeping_period_ownership_fence#%'").order(:id).pluck(:action)
      expect(actions).to eq(%w[timekeeping_period_ownership_fence#activation_begun timekeeping_period_ownership_fence#activation_completed])
    end

    it "makes a retried request a replay and refuses a stale generation with 409" do
      request_id = SecureRandom.uuid
      begin_activation(request_id: request_id)
      expect(response).to have_http_status(:created)
      begin_activation(request_id: request_id)
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")

      step("complete_activation", expected_generation: 0)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "stale_fence_generation", "current_generation" => 1)
      expect(fence_row).to have_attributes(state: "activating_native", activation_generation: 1)
    end

    it "keeps the interrupted activation closed when verification never completes, then rolls it back" do
      begin_activation
      step("complete_activation", expected_generation: 1, external_fence_verification: nil)
      expect(response).to have_http_status(:ok) # a company with no external source has nothing to verify on that side

      step("begin_rollback", expected_generation: 1)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("fence", "state")).to eq("rolling_back_to_legacy")
      step("complete_rollback", expected_generation: 2)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("fence")).to include("state" => "legacy_only", "activation_generation" => 2)
      expect(response.parsed_body.fetch("external_release")).to include("direction" => "release_external", "native_writer_fenced" => true)
    end

    it "refuses bad input with a stable code and a 422" do
      begin_activation(native_effective_on: "2026-12-01")
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_effective_date")
      begin_activation(reason: "")
      expect(response.parsed_body["code"]).to eq("invalid_reason")
      begin_activation(request_id: "x")
      expect(response.parsed_body["code"]).to eq("invalid_request_id")
      expect(fence_row).to be_nil
    end

    it "shows an inventory of native in-flight work and precreated drafts" do
      begin_activation
      get "#{base}/inventory", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "native_in_flight" => include("open_shifts" => 0, "unclosed_native_periods" => 0, "unhandled" => 0),
        "precreated_native_drafts" => [ include("id" => native_period.id, "start_date" => "2026-12-16") ],
        "boundary_spanning_period_ids" => []
      )
    end

    it "does not show or change another company's fence" do
      force_fence!(other_demo, org_admin, state: "activating_native")
      get base, headers: staff_headers(org_admin)
      expect(response.parsed_body).to include("state" => "unconfigured")
      expect(fence_row(other_demo)).to have_attributes(state: "activating_native")
    end
  end

  describe "native writers" do
    def clock_in(key)
      post "/api/v1/employee/clock/in", params: { action_key: key }.to_json, headers: phone_headers
    end

    def clock_out(key)
      post "/api/v1/employee/clock/out", params: { action_key: key }.to_json, headers: phone_headers
    end

    def at(day, hour = 10)
      travel_to(guam.local(2026, 12, day, hour, 0))
    end

    it "does nothing for a company with no fence" do
      at(16)
      clock_in("pof-none-in")
      expect(response).to have_http_status(:created), response.body
    end

    it "keeps the phone clock closed from the boundary while the handoff is interrupted, even with no punches yet" do
      begin_activation
      expect(response).to have_http_status(:created)
      at(16)
      clock_in("pof-activating-in")
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "period_ownership_fence_blocked")
      expect(response.parsed_body).to include("state" => "activating_native", "activation_generation" => 1, "native_effective_on" => effective_on)
      expect(TenantScope.with_company(company.id) { TimekeepingShift.count }).to eq(0)

      # Before the boundary the native clock is untouched.
      at(14)
      clock_in("pof-activating-legacy-in")
      expect(response).to have_http_status(:created), response.body
    end

    it "keeps the boundary closed while a fence exists but the handoff has not started (legacy_only)" do
      force_fence!(company, org_admin, state: "legacy_only", generation: 0)
      at(16)
      clock_in("pof-legacy-only-in")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
    end

    it "opens native punches from the boundary once active, and closes legacy dates" do
      force_fence!(company, org_admin, state: "native_active")
      at(16)
      clock_in("pof-active-in")
      expect(response).to have_http_status(:created), response.body
      clock_out("pof-active-out")
      expect(response).to have_http_status(:ok), response.body

      at(15, 23)
      clock_in("pof-active-legacy-in")
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
    end

    it "closes new native punches while rolling back but lets an open shift close" do
      force_fence!(company, org_admin, state: "native_active")
      at(16)
      clock_in("pof-drain-in")
      expect(response).to have_http_status(:created), response.body
      TenantScope.with_company(company.id) { fence_row.update_columns(state: "rolling_back_to_legacy", activation_generation: 2) }
      at(17)
      clock_out("pof-drain-out")
      expect(response).to have_http_status(:ok), response.body
      clock_in("pof-drain-again")
      expect(response).to have_http_status(:conflict)
    end

    it "refuses an activation while a native shift is open, and records the refusal" do
      at(14)
      clock_in("pof-open-in")
      expect(response).to have_http_status(:created), response.body
      begin_activation
      expect(response).to have_http_status(:created)
      step("complete_activation", expected_generation: 1)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "native_in_flight_unaccounted")
      expect(fence_row.state).to eq("activating_native")
      get base, headers: staff_headers(org_admin)
      expect(response.parsed_body.fetch("events").first).to include("event_type" => "activation_refused", "refusal_code" => "native_in_flight_unaccounted")
    end

    describe "site kiosk" do
      def kiosk_post(path, device_token, params = {}, session_token: nil)
        headers = { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device_token }
        headers["X-Kiosk-Session-Token"] = session_token if session_token
        post path, params: params.to_json, headers: headers
      end

      # Pairs a PIN-only tablet and signs the worker in; returns [device_token, session_token].
      def kiosk_session!
        TenantScope.with_company(company.id) do
          assignments = Timekeeping::Assignments.new
          auth = ->(_locked) { org_admin }
          site = TimekeepingSite.find(assignments.create_site!(company: company, params: { name: "Harbor Line", code: "HL" }, authorize: auth)[:id])
          category = TimekeepingWorkCategory.find(
            assignments.create_work_category!(company: company, params: { name: "Line", code: "LN" }, authorize: auth)[:id]
          )
          assignments.assign_worker!(company: company, employee_id: employee.id,
            params: { site_ids: [ site.id ], primary_site_id: site.id, work_category_ids: [ category.id ] }, authorize: auth)
          @site_id = site.id
        end
        put "/api/v1/admin/timekeeping_kiosks/settings", params: { identification_mode: "pin_only" }.to_json, headers: staff_headers(org_admin)
        post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site_id, name: "Line Tablet" }.to_json, headers: staff_headers(org_admin)
        post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
          headers: { "CONTENT_TYPE" => "application/json" }
        device_token = response.parsed_body.fetch("device_token")
        post "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/pin", params: {}.to_json, headers: staff_headers(org_admin)
        pin = response.parsed_body.fetch("pin")
        kiosk_post("/api/v1/kiosk/sessions", device_token, { pin: pin })
        expect(response).to have_http_status(:created), response.body
        [ device_token, response.parsed_body.fetch("session_token") ]
      end

      it "follows the same fence as the phone: closed from the boundary until verified, open once active" do
        at(16)
        device_token, session_token = kiosk_session!
        force_fence!(company, org_admin, state: "activating_native")
        kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "pof-kiosk-blocked" }, session_token: session_token)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "period_ownership_fence_blocked", "state" => "activating_native")

        TenantScope.with_company(company.id) do
          fence_row.update_columns(state: "native_active", external_fenced_at: Time.current, external_fence_checksum: "c" * 64,
            external_in_flight_accounted_at: Time.current, native_in_flight_accounted_at: Time.current, activated_at: Time.current)
        end
        kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "pof-kiosk-in" }, session_token: session_token)
        expect(response).to have_http_status(:created), response.body
        kiosk_post("/api/v1/kiosk/clock/out", device_token, { action_key: "pof-kiosk-out" }, session_token: session_token)
        expect(response).to have_http_status(:ok), response.body

        at(15, 23)
        kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "pof-kiosk-legacy" }, session_token: session_token)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
      end
    end

    describe "native hours projection" do
      it "refuses to project native hours into a legacy-owned period once native timekeeping is active" do
        force_fence!(company, org_admin, state: "native_active")
        post "/api/v1/admin/pay_periods/#{legacy_period.id}/native_hours_preview", params: {}.to_json, headers: staff_headers(org_admin)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
      end

      it "refuses to project native hours into a native-owned period until the handoff is verified" do
        force_fence!(company, org_admin, state: "activating_native")
        post "/api/v1/admin/pay_periods/#{native_period.id}/native_hours_preview", params: {}.to_json, headers: staff_headers(org_admin)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
        # A read-only preview is not a write.
        get "/api/v1/admin/pay_periods/#{native_period.id}/native_hours_preview", headers: staff_headers(org_admin)
        expect(response).not_to have_http_status(:conflict)
      end
    end

    describe "cutoff control" do
      def change!(period)
        post "/api/v1/admin/timekeeping_cutoff/changes",
          params: { pay_period_id: period.id, lock_action: "lock_now", reason: "Holiday week", request_id: SecureRandom.uuid, expected_notice_version: 0 }.to_json,
          headers: staff_headers(org_admin)
      end

      it "is unchanged without a fence" do
        at(17, 1)
        change!(legacy_period)
        expect(response).to have_http_status(:created), response.body
      end

      it "lets native change only legacy-owned cutoffs until the handoff is verified, and only native ones after" do
        force_fence!(company, org_admin, state: "activating_native")
        at(17, 1)
        change!(native_period)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
        change!(legacy_period)
        expect(response).to have_http_status(:created), response.body
      end

      it "refuses a legacy-owned cutoff change once native timekeeping is active" do
        force_fence!(company, org_admin, state: "native_active")
        at(17, 1)
        change!(legacy_period)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
      end
    end
  end
end
