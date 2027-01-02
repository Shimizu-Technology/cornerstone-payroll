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
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(company)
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

  describe "a real company and PAYROLL_PERIOD_OWNERSHIP_FENCE_ENABLED" do
    let!(:aire_client) { create(:company, organization: organization, name: "AIRE Client", subdomain_slug: "aire-fence-co", payroll_environment: "live") }
    let!(:aire_source) do
      create(:time_tracking_source, company: aire_client, source_type: "aire_services", cutoff_enforcement_starts_on: Date.new(2026, 10, 1))
    end

    def env_gate(value)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with(Timekeeping::PeriodOwnershipFence::REAL_COMPANY_ENV_KEY).and_return(value)
    end

    it "is 404 for a real company with an AIRE source while the variable is unset" do
      env_gate(nil)
      get base, headers: staff_headers(org_admin, target: aire_client)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
      begin_activation_for(aire_client)
      expect(response).to have_http_status(:not_found)
      expect(fence_row(aire_client)).to be_nil
    end

    it "opens the source-bound handoff to that company once it is \"true\", with Phone clock still off" do
      env_gate("true")
      get base, headers: staff_headers(org_admin, target: aire_client)
      expect(response).to have_http_status(:ok), response.body
      begin_activation_for(aire_client)
      expect(response).to have_http_status(:created), response.body
      expect(fence_row(aire_client)).to have_attributes(state: "activating_native", time_tracking_source_id: aire_source.id)
      # Completing still needs Phone clock and cutoff controls on (aborting doesn't).
      step("complete_activation", target: aire_client, expected_generation: 1)
      expect(response).to have_http_status(:not_found)
    end

    def begin_activation_for(target)
      step("begin_activation", target: target, native_effective_on: effective_on, expected_generation: 0)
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

    it "keeps a source-bound activation interrupted when verification never arrives, then rolls it back" do
      source = fence_source!(company)
      begin_activation
      expect(fence_row).to have_attributes(state: "activating_native", time_tracking_source_id: source.id)

      request_id = SecureRandom.uuid
      post "#{base}/complete_activation", params: { request_id: request_id, reason: "No proof yet", expected_generation: 1 }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["code"]).to eq("external_proof_missing")
      expect(response.headers).not_to have_key("X-Idempotent-Replay")
      expect(fence_row.state).to eq("activating_native")

      # Retrying the refused request replays the recorded refusal and says so.
      post "#{base}/complete_activation", params: { request_id: request_id, reason: "No proof yet", expected_generation: 1 }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "external_proof_missing", "replayed" => true)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(fence_row.state).to eq("activating_native")

      step("begin_rollback", expected_generation: 1)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("fence", "state")).to eq("rolling_back_to_legacy")
      step("complete_rollback", expected_generation: 2)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("fence")).to include("state" => "legacy_only", "activation_generation" => 2)
      expect(response.parsed_body.fetch("external_release")).to include("direction" => "release_external", "native_writer_fenced" => true,
        "activation_generation" => 2, "source_connection_uuid" => source.connection_uuid)
    end

    it "lets an operator abort an activation that never completed while Phone clock is off, and nothing else" do
      begin_activation
      TenantScope.with_company(company.id) do
        key = Timekeeping::Cutoff::PARENT_KEY
        ModuleSwitch.turn_off!(company, key, actor: org_admin, expected_id: ModuleSwitch.open_activation_id(company, key), reason: "Wording not approved yet")
      end
      step("complete_activation", expected_generation: 1)
      expect(response).to have_http_status(:not_found)
      get base, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok)

      step("begin_rollback", expected_generation: 1)
      expect(response).to have_http_status(:created), response.body
      step("complete_rollback", expected_generation: 2)
      expect(response).to have_http_status(:ok), response.body
      expect(fence_row).to have_attributes(state: "legacy_only", activation_generation: 2)
      # Back at legacy_only there is nothing left to abort.
      get base, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:not_found)
    end

    describe "replaying a lost complete_rollback response" do
      def switches_off!
        TenantScope.with_company(company.id) do
          key = Timekeeping::Cutoff::PARENT_KEY
          ModuleSwitch.turn_off!(company, key, actor: org_admin, expected_id: ModuleSwitch.open_activation_id(company, key), reason: "Wording not approved yet")
        end
      end

      def complete_rollback_with(request_id)
        post "#{base}/complete_rollback", params: { request_id: request_id, reason: "Rolled back", expected_generation: 2 }.to_json,
          headers: staff_headers(org_admin)
      end

      it "answers a retry of an aborted activation's complete_rollback with the exact release while the switches are off, and nothing else" do
        source = fence_source!(company)
        begin_activation
        switches_off!
        step("begin_rollback", expected_generation: 1)
        expect(response).to have_http_status(:created), response.body
        request_id = SecureRandom.uuid
        complete_rollback_with(request_id)
        expect(response).to have_http_status(:ok), response.body
        initial_body = response.body
        release = response.parsed_body.fetch("external_release")
        expect(response.headers).not_to have_key("X-Idempotent-Replay")

        # The response was lost; the same request comes back after the secret was rotated.
        rotate_fence_source_secret!(source)
        complete_rollback_with(request_id)
        expect(response).to have_http_status(:ok), response.body
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(response.parsed_body.fetch("external_release")).to eq(release)
        expect(response.parsed_body.dig("fence", "state")).to eq("legacy_only")
        # The wire bytes of the release are identical, key order included
        # (JSON.parse keeps the order the keys arrived in).
        replay_body = response.body
        initial_release_json = JSON.generate(JSON.parse(initial_body).fetch("external_release"))
        expect(JSON.generate(JSON.parse(replay_body).fetch("external_release"))).to eq(initial_release_json)
        expect(replay_body).to include(initial_release_json)
        expect(initial_body).to include(initial_release_json)

        complete_rollback_with(SecureRandom.uuid)
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body["code"]).to eq("module_switched_off")
      end

      it "doesn't open a native_active rollback's complete_rollback once the switches are off" do
        begin_activation
        step("complete_activation", expected_generation: 1)
        step("begin_rollback", expected_generation: 1)
        request_id = SecureRandom.uuid
        complete_rollback_with(request_id)
        expect(response).to have_http_status(:ok), response.body

        switches_off!
        complete_rollback_with(request_id)
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body["code"]).to eq("module_switched_off")
      end
    end

    it "forwards a valid signed proof from the request body and completes the activation" do
      source = fence_source!(company)
      begin_activation
      proof = external_fence_verification(fence_row, source)

      step("complete_activation", expected_generation: 1, external_fence_verification: proof)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("fence")).to include("state" => "native_active", "external_fence_checksum" => proof["checksum"])
      expect(fence_row.state).to eq("native_active")
    end

    it "builds a transition response from the transition's own snapshot, so the fence and release are one generation" do
      begin_activation
      step("complete_activation", expected_generation: 1)
      step("begin_rollback", expected_generation: 1)
      expect(Timekeeping::PeriodOwnershipFence::Presenter).not_to receive(:show)
      step("complete_rollback", expected_generation: 2)
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body.dig("fence", "activation_generation")).to eq(2)
      expect(body.dig("external_release", "activation_generation")).to eq(body.dig("fence", "activation_generation"))
      expect(body.fetch("events").first).to include("event_type" => "rollback_completed")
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

      # Dates before the boundary stay with the external writer, so the native
      # clock stays closed there too (never two writers on one date).
      at(14)
      clock_in("pof-activating-legacy-in")
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "period_ownership_fence_blocked")
      expect(TenantScope.with_company(company.id) { TimekeepingShift.count }).to eq(0)
    end

    it "keeps every date closed to the native clock while a fence exists but the handoff has not started (legacy_only)" do
      force_fence!(company, org_admin, state: "legacy_only", generation: 0)
      [ 16, 14 ].each do |day|
        at(day)
        clock_in("pof-legacy-only-in-#{day}")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
      end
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

    describe "a shift that crosses the boundary" do
      def post_clock(path, params)
        post "/api/v1/employee/clock/#{path}", params: params.to_json, headers: phone_headers
      end

      def shift_id_from_response
        response.parsed_body.dig("shift", "id")
      end

      def expect_fence_block!
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
      end

      # An overnight shift clocked in on a legacy date, before any fence existed.
      def open_legacy_shift!
        at(15, 22)
        clock_in("pof-legacy-shift-in")
        expect(response).to have_http_status(:created), response.body
        shift_id_from_response
      end

      it "refuses to close, or touch the breaks of, a shift that started on a date native does not own, even on a native date" do
        shift_id = open_legacy_shift!
        post_clock("breaks/start", { action_key: "pof-legacy-break", break_type: "paid_rest", shift_id: shift_id })
        expect(response).to have_http_status(:created), response.body
        force_fence!(company, org_admin, state: "native_active")

        at(16, 1)
        post_clock("breaks/end", { action_key: "pof-legacy-break-end", shift_id: shift_id })
        expect_fence_block!
        post_clock("out", { action_key: "pof-legacy-out", shift_id: shift_id })
        expect_fence_block!
        expect(TenantScope.with_company(company.id) { TimekeepingShift.find(shift_id).status }).to eq("on_break")
      end

      it "refuses to start a break on a shift that started on a legacy date" do
        shift_id = open_legacy_shift!
        force_fence!(company, org_admin, state: "native_active")
        at(16, 1)
        post_clock("breaks/start", { action_key: "pof-legacy-break-start", break_type: "paid_rest", shift_id: shift_id })
        expect_fence_block!
      end

      it "refuses to record an exception on a completed shift from a legacy date" do
        at(15, 8)
        clock_in("pof-exc-in")
        shift_id = shift_id_from_response
        at(15, 13)
        clock_out("pof-exc-out")
        expect(response).to have_http_status(:ok), response.body
        force_fence!(company, org_admin, state: "native_active")

        at(16, 10)
        post_clock("exceptions", { action_key: "pof-exc", shift_id: shift_id, exception_type: "meal_waiver", worker_consented: true,
          employer_consented: true, reason: "Short workday", evidence_summary: "Waiver ref 1" })
        expect_fence_block!
        expect(TenantScope.with_company(company.id) { TimekeepingShiftException.count }).to eq(0)
      end

      it "refuses a missed-clock-out recovery for a shift that started on a legacy date" do
        shift_id = open_legacy_shift!
        force_fence!(company, org_admin, state: "native_active")
        at(16, 9)
        post_clock("recoveries", { action_key: "pof-legacy-recover", recovery_kind: "missed_clock_out", recovery_source: "missed_punch",
          shift_id: shift_id, clocked_out_at: guam.local(2026, 12, 16, 2, 0).iso8601, reason: "Phone battery died at shift end" })
        expect_fence_block!
        expect(TenantScope.with_company(company.id) { TimekeepingShift.find(shift_id).status }).to eq("working")
      end

      it "lets a rollback drain a native shift with a missed-clock-out recovery (a close, not an open)" do
        force_fence!(company, org_admin, state: "native_active")
        at(16, 8)
        clock_in("pof-drain-recover-in")
        shift_id = shift_id_from_response
        TenantScope.with_company(company.id) { fence_row.update_columns(state: "rolling_back_to_legacy", activation_generation: 2) }

        at(17, 9)
        post_clock("recoveries", { action_key: "pof-drain-recover", recovery_kind: "missed_clock_out", recovery_source: "missed_punch",
          shift_id: shift_id, clocked_out_at: guam.local(2026, 12, 16, 17, 0).iso8601, reason: "Phone battery died at shift end" })
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("shift", "status")).to eq("completed")
      end

      it "still refuses an outage-shift recovery (an open) while rolling back" do
        force_fence!(company, org_admin, state: "rolling_back_to_legacy", generation: 2)
        at(17, 9)
        post_clock("recoveries", { action_key: "pof-outage", recovery_kind: "outage_shift", recovery_source: "outage",
          clocked_in_at: guam.local(2026, 12, 16, 8, 0).iso8601, clocked_out_at: guam.local(2026, 12, 16, 16, 0).iso8601,
          reason: "Network outage at the site" })
        expect_fence_block!
      end
    end

    it "refuses begin_activation while a native shift is open, creates no fence row, and succeeds after the worker clocks out" do
      at(14)
      clock_in("pof-open-in")
      expect(response).to have_http_status(:created), response.body
      begin_activation
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "native_in_flight_unaccounted")
      expect(response.parsed_body.dig("native_in_flight", "open_shifts")).to eq(1)
      expect(fence_row).to be_nil
      clock_out("pof-open-out")
      expect(response).to have_http_status(:ok), response.body
      begin_activation
      expect(response).to have_http_status(:created), response.body
      expect(fence_row).to have_attributes(state: "activating_native", activation_generation: 1)
    end

    it "refuses complete_activation while a native shift is open (defense in depth), and records the refusal" do
      at(14)
      clock_in("pof-open-in")
      expect(response).to have_http_status(:created), response.body
      # begin_activation refuses an open shift, so the interrupted-activation
      # state with a still-open shift is a DB fixture (the fence row is forced).
      force_fence!(company, org_admin, state: "activating_native")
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

      it "refuses to clock out a kiosk shift that started on a legacy date once native is active" do
        travel_to(guam.local(2026, 12, 15, 23, 59))
        device_token, session_token = kiosk_session!
        kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "pof-kiosk-overnight-in" }, session_token: session_token)
        expect(response).to have_http_status(:created), response.body
        shift_id = response.parsed_body.dig("shift", "id")

        force_fence!(company, org_admin, state: "native_active")
        travel_to(guam.local(2026, 12, 16, 0, 0, 30))
        kiosk_post("/api/v1/kiosk/clock/out", device_token, { action_key: "pof-kiosk-overnight-out" }, session_token: session_token)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
        expect(TenantScope.with_company(company.id) { TimekeepingShift.find(shift_id).status }).to eq("working")
      end

      it "checks a delayed punch's backdated time, not its arrival, so a post-midnight delivery can't open a legacy-dated shift" do
        travel_to(guam.local(2026, 12, 15, 23, 59, 0))
        device_token, session_token = kiosk_session!
        force_fence!(company, org_admin, state: "native_active")

        # Arrives on the 16th (native) but was counted 60 s earlier, so it is recorded on the 15th (legacy).
        travel_to(guam.local(2026, 12, 16, 0, 0, 30))
        kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "pof-kiosk-delayed-in", queued_ms: 60_000 }, session_token: session_token)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
        expect(TenantScope.with_company(company.id) { TimekeepingShift.where(company_id: company.id).count }).to eq(0)

        # The same punch counted on time is recorded on the 16th and opens.
        kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "pof-kiosk-ontime-in" }, session_token: session_token)
        expect(response).to have_http_status(:created), response.body
      end

      it "refuses to undo a punch on a shift whose own work date the native writer no longer owns" do
        travel_to(guam.local(2026, 12, 15, 23, 59, 50))
        device_token, session_token = kiosk_session!
        kiosk_post("/api/v1/kiosk/clock/in", device_token, { action_key: "pof-kiosk-undo-in" }, session_token: session_token)
        expect(response).to have_http_status(:created), response.body
        shift_id = response.parsed_body.dig("shift", "id")

        force_fence!(company, org_admin, state: "native_active")
        travel_to(guam.local(2026, 12, 16, 0, 0, 5))
        kiosk_post("/api/v1/kiosk/actions/pof-kiosk-undo-in/undo", device_token, {}, session_token: session_token)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
        expect(TenantScope.with_company(company.id) { TimekeepingShift.find(shift_id).undone? }).to be(false)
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
      # The fence is checked after the caller is authorized, which needs a review group.
      before do
        TenantScope.with_company(company.id) do
          group = TimekeepingReviewGroup.create!(company: company, name: "Fence Group", code: "FENCE", status: "active", created_by_user: org_admin)
          TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: org_admin, assigned_by_user: org_admin,
            assigned_at: Time.current, status: "active")
        end
      end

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
        # The read-only preview is refused too: Payroll time apply reads it,
        # so it must never show hours for a period native doesn't own.
        get "/api/v1/admin/pay_periods/#{native_period.id}/native_hours_preview", headers: staff_headers(org_admin)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
      end

      it "answers an unauthorized caller 403, never a 409 that discloses the fence state" do
        force_fence!(company, org_admin, state: "activating_native")
        CompanyAssignment.where(user_id: [ manager.id, accountant.id ], company_id: company.id).destroy_all
        [ supervisor, manager, accountant ].each do |user|
          post "/api/v1/admin/pay_periods/#{native_period.id}/native_hours_preview", params: {}.to_json, headers: staff_headers(user)
          expect(response).to have_http_status(:forbidden), "#{user.role}: #{response.body}"
          expect(response.body).not_to include("period_ownership_fence_blocked", "activating_native", "native_effective_on")
        end
      end
    end

    describe "cutoff control" do
      before { set_time_cutoff_mode!(company, "remind") }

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

      it "lets native change no cutoff until the handoff is verified: legacy periods belong to the external writer" do
        force_fence!(company, org_admin, state: "activating_native")
        at(17, 1)
        [ native_period, legacy_period ].each do |period|
          change!(period)
          expect(response).to have_http_status(:conflict), response.body
          expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
        end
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
