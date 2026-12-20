# frozen_string_literal: true

require "rails_helper"

# p3.17 (#890): Scheduled clock handoff readiness gate & rehearsal admin HTTP
# API. Firm admins only (super_admin, org_admin, admin); refuses
# time_supervisor, manager, accountant, employee, View As, and Clerk `act`
# impersonation with 403; dark-gated (404 before input validation/DB lookup);
# every response carries Cache-Control: private, no-store.
RSpec.describe "Timekeeping handoff rehearsals API", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers
  include PeriodOwnershipFenceHelpers
  include ExternalWorkforceHistoryHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let!(:company) { aire_demo_company(name: "Harbor Finch Demo", organization: organization) }
  let!(:dark_demo) { aire_demo_company(name: "Dark Handoff Demo", organization: organization) }
  let!(:real_company) { create(:company, organization: organization, name: "Real Client", demo: false, payroll_environment: "live", subdomain_slug: "real-handoff-co") }

  let!(:super_admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_hr_super") }
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_hr_owner") }
  let!(:firm_admin) { create(:user, role: :admin, organization: organization, company: company, clerk_id: "user_hr_admin") }
  let!(:manager) { create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_hr_manager") }
  let!(:accountant) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_hr_accountant") }
  let!(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, clerk_id: "user_hr_sup",
      email: "sup.hr@demo-clock.example")
  end
  let!(:employee) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz") }
  let!(:worker_user) do
    create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_hr_worker",
      email: "ana.hr@demo-clock.example")
  end
  let!(:legacy_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15),
      pay_date: Date.new(2026, 12, 20), status: "committed", committed_at: guam.local(2026, 12, 10, 8, 0),
      committed_by_id: org_admin.id)
  end
  let!(:native_draft) do
    create(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31),
      pay_date: Date.new(2027, 1, 5), status: "draft")
  end

  let(:base) { "/api/v1/admin/timekeeping_handoff_rehearsals" }
  let(:fence_base) { "/api/v1/admin/timekeeping_period_ownership_fence" }
  let(:effective_on) { "2026-12-16" }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "sup.hr@demo-clock.example,ana.hr@demo-clock.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    travel_to(guam.local(2026, 12, 10, 9, 0))
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_fence_switches!(company, org_admin)
    TenantScope.with_company(company.id) do
      CompanyAssignment.create!(user: supervisor, company: company, granted_by: org_admin)
      CompanyAssignment.create!(user: manager, company: company, granted_by: org_admin)
    end
    TenantScope.with_company(dark_demo.id) do
      ModuleSwitch.turn_on_for_demo!(dark_demo, Timekeeping::Cutoff::PARENT_KEY, actor: org_admin, expected_id: nil)
    end
  end

  after { travel_back }

  def staff_headers(user, target: company, act: nil)
    bearer(user.clerk_id, **(act ? { act: act } : {})).merge(
      "X-Company-Id" => target.id.to_s,
      "X-Organization-Id" => target.organization_id.to_s,
      "CONTENT_TYPE" => "application/json"
    )
  end

  describe "RBAC, impersonation refusal, dark-gating, and Cache-Control" do
    it "allows super_admin, org_admin, and admin and sets Cache-Control: private, no-store" do
      [ super_admin, org_admin, firm_admin ].each do |user|
        get base, headers: staff_headers(user)
        expect(response).to have_http_status(:ok), "#{user.role}: #{response.body}"
        expect(response.headers["Cache-Control"]).to include("no-store")
        expect(response.parsed_body).to include("contract_version" => 1, "fence_state" => "unconfigured")
      end
    end

    it "refuses time_supervisor, manager, accountant, and employee with 403 and no-store" do
      [ supervisor, manager, accountant, worker_user ].each do |user|
        get base, headers: staff_headers(user)
        expect(response).to have_http_status(:forbidden), "Expected 403 for #{user.role}, got #{response.status}"
        expect(response.headers["Cache-Control"]).to include("no-store")

        post "#{base}/rehearse",
          params: { request_id: SecureRandom.uuid, native_effective_on: effective_on, reason: "Denied" }.to_json,
          headers: staff_headers(user)
        expect(response).to have_http_status(:forbidden)
        expect(response.headers["Cache-Control"]).to include("no-store")
      end
    end

    it "refuses Clerk act impersonation and View As grants with 403" do
      post "#{base}/evaluate",
        params: { request_id: SecureRandom.uuid, native_effective_on: effective_on, reason: "Acting session" }.to_json,
        headers: staff_headers(org_admin, act: { "sub" => super_admin.clerk_id })
      expect(response).to have_http_status(:forbidden)
      expect(response.headers["Cache-Control"]).to include("no-store")

      allow(Current).to receive(:view_as_grant)
        .and_return(instance_double(ViewAsGrant, company_id: company.id, company: company))
      get base, headers: staff_headers(org_admin)
      expect(response).to have_http_status(:forbidden)
      expect(response.headers["Cache-Control"]).to include("no-store")
    end

    it "hides all six endpoints from an active real company even with both clock switches on" do
      claims = { "sub" => org_admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
      TenantScope.with_company(real_company.id) do
        Timekeeping::PolicySettings.record_wording_approval!(company: real_company, actor: org_admin, note: "Approved wording",
          expected_version: Timekeeping::PolicySettings.for(real_company).version,
          expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
        CompanyWorkweek.create!(
          company: real_company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
          effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
        )
        checks = ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" }
        ModuleSwitch.turn_on!(real_company, ModuleSwitch::PHONE_CLOCK_KEY, actor: org_admin, expected_id: nil,
          checks: checks, session_claims: claims)
        ModuleSwitch.turn_on!(real_company, ModuleSwitch::CUTOFF_CONTROLS_KEY, actor: org_admin, expected_id: nil)
        expect(Timekeeping::Cutoff.controls_enabled?(real_company)).to be(true)
      end

      headers = staff_headers(org_admin, target: real_company)
      expect do
        [ base, "#{base}/1", "#{base}/readiness?native_effective_on=#{effective_on}" ].each do |path|
          get path, headers: headers
          expect(response).to have_http_status(:not_found)
          expect(response.parsed_body["code"]).to eq("module_switched_off")
        end
        %w[evaluate rehearse pin_drafts].each do |action|
          post "#{base}/#{action}", headers: headers,
            params: { request_id: SecureRandom.uuid, native_effective_on: effective_on, reason: "Denied" }.to_json
          expect(response).to have_http_status(:not_found)
          expect(response.parsed_body["code"]).to eq("module_switched_off")
        end
      end.not_to change { TenantScope.with_company(real_company.id) { AuditLog.where(company_id: real_company.id).count } }
    end

    it "returns 404 before input validation for non-demo companies or when cutoff_controls switch is off" do
      [ real_company, dark_demo ].each do |target|
        # Send deliberately invalid params — 404 MUST happen BEFORE input validation!
        get "#{base}/readiness?native_effective_on=not-a-date", headers: staff_headers(org_admin, target: target)
        expect(response).to have_http_status(:not_found)
        expect(response.headers["Cache-Control"]).to include("no-store")

        post "#{base}/rehearse",
          params: { request_id: "invalid", native_effective_on: "bad", reason: "" }.to_json,
          headers: staff_headers(org_admin, target: target)
        expect(response).to have_http_status(:not_found)
        expect(response.headers["Cache-Control"]).to include("no-store")
      end
    end
  end

  describe "shadow difference validation" do
    def evaluate_with(differences)
      post "#{base}/evaluate", headers: staff_headers(org_admin),
        params: { request_id: SecureRandom.uuid, native_effective_on: effective_on, reason: "Compare hours",
                  shadow_differences: differences }.to_json
    end

    def expect_invalid(differences)
      expect { evaluate_with(differences) }.not_to change { TimekeepingHandoffRehearsal.count }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invalid_shadow_differences")
    end

    it "rejects invalid hours, cents and paying path counts even for zero differences" do
      [ { hours_diff: "abc" }, { hours_diff: "NaN" }, { hours_diff: "Infinity" },
        { amount_cents_diff: "1.5" }, { paying_path_count: -1 }, { paying_path_count: 2**31 },
        { owner_user_id: "not an id" } ].each { |item| expect_invalid([ item ]) }
    end

    it "rejects a nonexistent owner" do
      expect_invalid([ { hours_diff: 1, owner_user_id: 2**63 - 1 } ])
    end

    it "rejects an owner from another organization without disclosing their identity" do
      other = create(:company, organization: create(:organization))
      outsider = create(:user, role: :org_admin, organization: other.organization, company: other)
      expect_invalid([ { hours_diff: 1, owner_user_id: outsider.id } ])
      expect(response.body).not_to include(outsider.name)
    end

    it "rejects an owner who cannot access this company within the organization" do
      outsider = create(:user, role: :manager, organization: organization, company: real_company)
      expect_invalid([ { hours_diff: 1, owner_user_id: outsider.id } ])
    end

    it "rejects malformed or oversized arrays and accepts 200 entries with a scoped owner" do
      expect_invalid({ hours_diff: 1 })
      expect_invalid([ "bad entry" ])
      expect_invalid(Array.new(201) { { hours_diff: 0 } })
      evaluate_with(Array.new(199) { { hours_diff: 0 } } + [ { hours_diff: "1.25", owner_user_id: org_admin.id.to_s } ])
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("rehearsal", "items")).to include(a_hash_including("owner_user_id" => org_admin.id))
    end
  end

  describe "readiness, evaluate, pin_drafts, rehearse, and p3.16 gate over HTTP" do
    it "evaluates blockers, replays idempotently, pins drafts, clears, and runs the E2E rehearsal on Harbor Finch Demo" do
      # 1. Read-only readiness check clears on clean demo company.
      get "#{base}/readiness?native_effective_on=#{effective_on}", headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("outcome" => "cleared", "blocking_count" => 0, "disburses_money" => false)

      # 2. Persist a blocked evaluation with unexplained shadow difference + idempotent replay.
      eval_req_id = SecureRandom.uuid
      post "#{base}/evaluate",
        params: {
          request_id: eval_req_id,
          native_effective_on: effective_on,
          reason: "Rehearse failing shadow diff",
          mode: "rehearsal_dry_run",
          shadow_differences: [ { "item_key" => "http_shadow_1", "hours_diff" => "3.00", "amount_cents_diff" => 6600, "explained" => false } ]
        }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created)
      blocked_id = response.parsed_body.dig("rehearsal", "id")
      expect(response.parsed_body.dig("rehearsal", "outcome")).to eq("blocked")
      expect(response.parsed_body.dig("rehearsal", "blocking_codes")).to include("unexplained_difference")
      expect(response.parsed_body.dig("rehearsal", "clearance_digest")).to be_nil

      # Replay with same request_id returns 200 + X-Idempotent-Replay: true.
      post "#{base}/evaluate",
        params: {
          request_id: eval_req_id,
          native_effective_on: effective_on,
          reason: "Rehearse failing shadow diff",
          mode: "rehearsal_dry_run"
        }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body.dig("rehearsal", "id")).to eq(blocked_id)

      # Reusing same request_id for a different mode returns 409 request_reused.
      post "#{base}/rehearse",
        params: { request_id: eval_req_id, native_effective_on: effective_on, reason: "Reuse conflict" }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("request_reused")

      # 3. GET show returns full per-item breakdown.
      get "#{base}/#{blocked_id}", headers: staff_headers(firm_admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("rehearsal", "items")).to be_an(Array)
      expect(response.parsed_body.dig("rehearsal", "items").any? { |i| i["blocking_code"] == "unexplained_difference" }).to be(true)

      # 4. Pin precreated native drafts.
      post "#{base}/pin_drafts",
        params: { request_id: SecureRandom.uuid, native_effective_on: effective_on, reason: "Pin Dec 16 draft" }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["pinned_count"]).to eq(1)
      expect(response.parsed_body["external_claim_refused_code"]).to eq("period_owned_by_native_timekeeping")

      # 5. Full E2E rehearsal drill via HTTP.
      post "#{base}/rehearse",
        params: { request_id: SecureRandom.uuid, native_effective_on: effective_on, reason: "Full E2E drill", include_rollback: true }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created)
      expect(response.parsed_body["disburses_money"]).to be(false)
      expect(response.parsed_body["drill_passed"]).to be(true)
      expect(response.parsed_body.dig("rehearsal", "summary", "drill_passed")).to be(true)
      expect(response.parsed_body.dig("rehearsal", "mode")).to eq("rehearsal_e2e")
      expect(response.parsed_body.dig("rehearsal", "outcome")).to eq("cleared")
      expect(response.parsed_body.dig("phases", "phase_a_failing_checks", "switch_stopped")).to be(true)
      expect(response.parsed_body.dig("phases", "phase_b_cleared_gate", "routed_forward_paying_path_count")).to eq(1)
      expect(response.parsed_body.dig("phases", "phase_c_activation_and_fence_proof", "prior_calendar_refused_on_native_draft")).to be(true)
      expect(response.parsed_body.dig("phases", "phase_d_rollback_rehearsal", "rolled_back_state")).to eq("legacy_only")

      # 6. Clear evaluation + execute real p3.16 fence activation using clearance_digest!
      post "#{base}/evaluate",
        params: { request_id: SecureRandom.uuid, native_effective_on: effective_on, reason: "Final readiness clearance" }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created)
      clearance_digest = response.parsed_body.dig("rehearsal", "clearance_digest")
      expect(clearance_digest).to match(/\A[0-9a-f]{64}\z/)

      post "#{fence_base}/begin_activation",
        params: {
          request_id: SecureRandom.uuid,
          native_effective_on: effective_on,
          expected_generation: 0,
          reason: "Activate with clearance",
          clearance_digest: clearance_digest
        }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("fence", "state")).to eq("activating_native")
    end
  end
end
