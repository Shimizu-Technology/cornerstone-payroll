# frozen_string_literal: true

require "rails_helper"

# WISP addendum §12 G-20: live (non-demo) company employee-app and view-only
# support paths must fail closed in production if runtime RLS enforcement or
# global MFA drifts off, while demo companies and staff paths stay unchanged.
RSpec.describe "Live employee app runtime protection gate (G-20)", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:enforcement) { EmployeeAppSwitch::Enforcement }
  let(:organization) { create(:organization) }
  let(:live_company) { create(:company, organization: organization, name: "Live Client Co", subdomain_slug: "live-client-g20") }
  let(:live_origin) { "https://live-client-g20.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }
  let(:live_employee) do
    create(:employee, company: live_company, first_name: "Casey", last_name: "Santos",
      email: "casey.santos@live-client.example", date_of_birth: Date.new(1992, 3, 14))
  end
  let(:live_worker) do
    create(:user, role: :portal_employee, company: live_company, organization: organization,
      clerk_id: "user_g20_live_worker", email: "casey.santos@live-client.example")
  end
  let!(:live_link) { EmployeeAccountLink.create!(user: live_worker, company: live_company, employee: live_employee, status: "active") }

  let(:staff) do
    create(:user, role: :super_admin, view_as_allowed: true, company: live_company, organization: organization,
      clerk_id: "user_g20_staff", name: "Support Lead")
  end
  let(:live_client) do
    create(:user, :with_client_assignment, role: :client, company: live_company, organization: organization,
      clerk_id: "user_g20_client", name: "Client Manager")
  end

  let(:demo_company) { create_demo_company(organization: organization, subdomain_slug: "harborfinch-g20") }
  let(:demo_origin) { "https://harborfinch-g20.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }
  let(:demo_email) { "demo.worker@demo-mail.example" }
  let(:demo_employee) { create(:employee, company: demo_company, first_name: "Robin", last_name: "Demo", email: demo_email) }
  let(:demo_worker) do
    create(:user, role: :portal_employee, company: demo_company, organization: organization,
      clerk_id: "user_g20_demo_worker", email: demo_email)
  end
  let!(:demo_link) { EmployeeAccountLink.create!(user: demo_worker, company: demo_company, employee: demo_employee, status: "active") }

  let(:enforced_db_state) do
    { phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: RlsTables::PROTECTED_TABLES.size,
      protected_tables: RlsTables::PROTECTED_TABLES.size }
  end
  let(:shadow_db_state) do
    { phase: "shadow", enforced: false, kill_switch_bypass: false, enforced_tables: 0,
      protected_tables: RlsTables::PROTECTED_TABLES.size }
  end
  let(:prod_env) do
    {
      "DEPLOYMENT_ENV" => "production",
      "REQUIRE_MFA" => "true",
      "RLS_CONTEXT_GUARD_MODE" => "raise",
      "RLS_DATABASE_URL" => "postgres://payroll_app@db.example.test/payroll",
      "VIEW_AS_READY" => "true",
      "CLERK_AUTHORIZED_PARTIES" => EmployeeLinkHelpers::PAYROLL_ORIGIN,
      DemoOutbound::ENV_KEY => demo_email
    }
  end

  around do |example|
    saved = prod_env.keys.index_with { |key| ENV[key] }
    prod_env.each { |key, value| ENV[key] = value }
    example.run
  ensure
    saved.each { |key, value| ENV[key] = value }
  end

  before do
    enable_employee_app!(live_company, subdomain: true)
    enable_employee_app!(demo_company, subdomain: true)
    allow(Rails.env).to receive(:production?).and_return(true)
    # Hosted production checks each company web address over HTTPS before
    # inviting (EmployeeLinks::SubdomainReadiness); these addresses are live.
    allow(EmployeeLinks::SubdomainReadiness).to receive(:probe).and_return(true)
    allow(enforcement).to receive(:database_state).and_return(enforced_db_state)
    allow(RlsDatabase).to receive(:verify_runtime!).and_return(true)
    allow(RlsDatabase).to receive(:bypass_state).and_return(false)
    enforcement.reset_cache!
  end

  def mfa_bearer(subject, **options)
    bearer(subject, **{ fva: [ 1, 1 ], two_factor_enabled: true }.merge(options))
  end

  def stub_monotonic_clock(offset)
    allow(Process).to receive(:clock_gettime).and_wrap_original do |original, *args|
      args == [ Process::CLOCK_MONOTONIC ] ? original.call(*args) + offset.first : original.call(*args)
    end
  end

  def live_context_headers(link_id: live_link.id.to_s)
    mfa_bearer(live_worker.clerk_id, azp: live_origin).merge("X-Employee-Link-Id" => link_id, "Origin" => live_origin)
  end

  def start_view_as!(company:, target:, type:)
    post "/api/v1/auth/view_as",
      params: { target_type: type, target_id: target.id, reason: "Support check" },
      as: :json,
      headers: mfa_bearer(staff.clerk_id).merge("X-Company-Id" => company.id.to_s)
  end

  def expect_unavailable_403!
    expect(response).to have_http_status(:forbidden), response.body
    expect(response.parsed_body).to eq(
      "error" => enforcement::UNAVAILABLE_MESSAGE,
      "code" => "employee_app_unavailable"
    )
    expect(response.body).not_to match(/rls|mfa|pg_class|kill_switch|require_mfa/i)
  end

  describe "EmployeeAppSwitch::Enforcement & CompanyFeatures unit checks" do
    it "allows live companies when RLS and MFA both hold, and refuses on any single drift" do
      expect(enforcement.live_runtime_allowed?(live_company)).to be(true)
      expect(CompanyFeatures.for(live_company).employee_portal_enabled?).to be(true)
      expect(CompanyFeatures.for(live_company).subdomain_enabled?).to be(true)

      # Database RLS drift (shadow, partial, bypassed, unknown, not_installed)
      [
        shadow_db_state,
        enforced_db_state.merge(phase: "partial", enforced: false),
        enforced_db_state.merge(phase: "bypassed", enforced: false, kill_switch_bypass: true),
        enforced_db_state.merge(phase: "unknown", enforced: false, kill_switch_bypass: nil),
        enforced_db_state.merge(phase: "not_installed", enforced: false)
      ].each do |drifted_state|
        enforcement.reset_cache!
        allow(enforcement).to receive(:database_state).and_return(drifted_state)
        expect(enforcement.live_runtime_reasons(live_company)).to include(:rls_database_not_enforced), drifted_state.inspect
        expect(CompanyFeatures.for(live_company).employee_portal_enabled?).to be(false), drifted_state.inspect
      end

      # Guard mode drift
      allow(enforcement).to receive(:database_state).and_return(enforced_db_state)
      enforcement.reset_cache!
      %w[log off].each do |mode|
        ENV["RLS_CONTEXT_GUARD_MODE"] = mode
        expect(enforcement.live_runtime_reasons(live_company)).to include(:rls_guard_not_raise)
        expect(CompanyFeatures.for(live_company).employee_portal_enabled?).to be(false)
      end
      ENV["RLS_CONTEXT_GUARD_MODE"] = "raise"

      # Runtime role / URL drift
      ENV["RLS_DATABASE_URL"] = nil
      expect(enforcement.live_runtime_reasons(live_company)).to include(:rls_runtime_role_invalid)
      expect(CompanyFeatures.for(live_company).employee_portal_enabled?).to be(false)
      ENV["RLS_DATABASE_URL"] = "postgres://payroll_app@db.example.test/payroll"

      enforcement.reset_cache!
      allow(RlsDatabase).to receive(:verify_runtime!).and_raise(RlsDatabase::InvalidRuntimeRoleError, "BYPASSRLS role")
      expect(enforcement.live_runtime_reasons(live_company)).to include(:rls_runtime_role_invalid)
      expect(CompanyFeatures.for(live_company).employee_portal_enabled?).to be(false)
      allow(RlsDatabase).to receive(:verify_runtime!).and_return(true)
      enforcement.reset_cache!

      # Global MFA drift
      ENV["REQUIRE_MFA"] = "false"
      expect(enforcement.live_runtime_reasons(live_company)).to eq([ :mfa_not_enforced ])
      expect(CompanyFeatures.for(live_company).employee_portal_enabled?).to be(false)
      expect(CompanyFeatures.for(live_company).subdomain_enabled?).to be(false)
    end

    it "gates only production deployments and fails closed if DEPLOYMENT_ENV is missing or invalid in Rails production" do
      ENV["REQUIRE_MFA"] = "false"

      # Explicit production deployment fails closed.
      ENV["DEPLOYMENT_ENV"] = "production"
      expect(enforcement.live_runtime_gate_active?).to be(true)
      expect(enforcement.live_runtime_reasons(live_company)).to eq([ :mfa_not_enforced ])

      # Missing, blank, or invalid DEPLOYMENT_ENV while Rails.env.production? stays fail-closed.
      [ nil, "", "prod" ].each do |value|
        ENV["DEPLOYMENT_ENV"] = value
        expect(enforcement.live_runtime_gate_active?).to be(true), "expected fail-closed for DEPLOYMENT_ENV=#{value.inspect}"
        expect(enforcement.live_runtime_reasons(live_company)).to eq([ :mfa_not_enforced ])
      end

      # Contained non-production deployments running RAILS_ENV=production bypass the live gate.
      %w[local staging].each do |deployment|
        ENV["DEPLOYMENT_ENV"] = deployment
        expect(enforcement.live_runtime_gate_active?).to be(false), "expected gate off for DEPLOYMENT_ENV=#{deployment}"
        expect(enforcement.live_runtime_reasons(live_company)).to eq([])
        expect(CompanyFeatures.for(live_company).employee_portal_enabled?).to be(true)
      end

      # Non-production Rails.env never activates the gate even if DEPLOYMENT_ENV=production.
      ENV["DEPLOYMENT_ENV"] = "production"
      allow(Rails.env).to receive(:production?).and_return(false)
      expect(enforcement.live_runtime_gate_active?).to be(false)
      expect(enforcement.live_runtime_reasons(live_company)).to eq([])
    end

    it "caches transient runtime role errors only briefly, logs error class, reports :rls_check_unavailable, and recovers" do
      clock_offset = [ 0.0 ]
      stub_monotonic_clock(clock_offset)
      allow(Rails.logger).to receive(:warn)
      calls = 0
      allow(RlsDatabase).to receive(:verify_runtime!) do
        calls += 1
        raise ActiveRecord::ConnectionTimeoutError, "pool exhausted" if calls == 1

        true
      end
      enforcement.reset_cache!

      # First call fails closed with distinct :rls_check_unavailable reason and logs the error class.
      expect(enforcement.live_runtime_reasons(live_company)).to eq([ :rls_check_unavailable ])
      expect(Rails.logger).to have_received(:warn).with(/runtime role check failed: ActiveRecord::ConnectionTimeoutError/)

      # Within UNAVAILABLE_CACHE_SECONDS the failure is reused without asking the pool again.
      clock_offset[0] += enforcement::UNAVAILABLE_CACHE_SECONDS - 0.5
      expect(enforcement.live_runtime_reasons(live_company)).to eq([ :rls_check_unavailable ])
      expect(calls).to eq(1)

      # Once it expires (well before ROLE_CACHE_SECONDS), the next call retries and recovers.
      clock_offset[0] += 1
      expect(enforcement.live_runtime_reasons(live_company)).to eq([])
      expect(calls).to eq(2)
    end

    it "keeps a pool checkout timeout cached from when the checkout gave up, not when it started" do
      clock_offset = [ 0.0 ]
      stub_monotonic_clock(clock_offset)
      allow(Rails.logger).to receive(:warn)
      allow(enforcement).to receive(:database_state).and_call_original
      checkouts = 0
      allow(ActiveRecord::Base.connection_pool).to receive(:with_connection) do
        checkouts += 1
        # The checkout waits out a 5-second timeout before failing.
        clock_offset[0] += 5
        raise ActiveRecord::ConnectionTimeoutError, "could not obtain a connection from the pool"
      end
      enforcement.reset_cache!

      # Each answer is reused right after its failed checkout, with no further checkout.
      expect(enforcement.runtime_role_status).to eq(:unavailable)
      expect(enforcement.runtime_role_status).to eq(:unavailable)
      expect(checkouts).to eq(1)
      expect(Rails.logger).to have_received(:warn).with(/runtime role check failed: ActiveRecord::ConnectionTimeoutError/)

      expect(enforcement.cached_state).to include(unavailable: true)
      expect(enforcement.cached_state).to include(unavailable: true)
      expect(checkouts).to eq(2)
      expect(Rails.logger).to have_received(:warn).with(/database state unavailable: ActiveRecord::ConnectionTimeoutError/)
    end

    it "classifies a privilege error on the role check as :rls_runtime_role_invalid and caches it like a verified-bad role" do
      clock_offset = [ 0.0 ]
      stub_monotonic_clock(clock_offset)
      allow(Rails.logger).to receive(:warn)
      calls = 0
      allow(RlsDatabase).to receive(:verify_runtime!) do
        calls += 1
        begin
          raise PG::InsufficientPrivilege, "permission denied for schema rls_admin"
        rescue PG::InsufficientPrivilege => error
          raise ActiveRecord::StatementInvalid, error.message
        end
      end
      enforcement.reset_cache!

      expect(enforcement.live_runtime_reasons(live_company)).to eq([ :rls_runtime_role_invalid ])
      expect(Rails.logger).to have_received(:warn).with(/runtime role check refused: ActiveRecord::StatementInvalid/)

      # Cached for ROLE_CACHE_SECONDS, not rechecked every request.
      clock_offset[0] += enforcement::ROLE_CACHE_SECONDS - 1
      expect(enforcement.live_runtime_reasons(live_company)).to eq([ :rls_runtime_role_invalid ])
      expect(calls).to eq(1)

      clock_offset[0] += 2
      expect(enforcement.live_runtime_reasons(live_company)).to eq([ :rls_runtime_role_invalid ])
      expect(calls).to eq(2)
    end

    it "keeps other statement errors on the role check as :rls_check_unavailable" do
      allow(RlsDatabase).to receive(:verify_runtime!).and_raise(ActiveRecord::StatementInvalid, "PG::QueryCanceled: canceling statement due to statement timeout")
      enforcement.reset_cache!

      expect(enforcement.live_runtime_reasons(live_company)).to eq([ :rls_check_unavailable ])
    end

    it "keeps a wrapped non-privilege PG error (a real cause) on the role check as :rls_check_unavailable" do
      raised = nil
      allow(RlsDatabase).to receive(:verify_runtime!) do
        begin
          raise PG::QueryCanceled, "canceling statement due to statement timeout"
        rescue PG::QueryCanceled => error
          raised = ActiveRecord::StatementInvalid.new(error.message)
          raise raised
        end
      end
      enforcement.reset_cache!

      expect(enforcement.live_runtime_reasons(live_company)).to eq([ :rls_check_unavailable ])
      expect(raised.cause).to be_a(PG::QueryCanceled)
    end

    it "lets a verified answer replace a sibling's unavailable entry that landed first, but not a sibling's verified one" do
      # A sibling thread stores its fast unavailable answer while this check runs.
      allow(RlsDatabase).to receive(:verify_runtime!) do
        enforcement::ROLE_CACHE.set([ :unavailable, enforcement.monotonic_now + enforcement::UNAVAILABLE_CACHE_SECONDS ].freeze)
        true
      end
      enforcement.reset_cache!
      expect(enforcement.runtime_role_status).to eq(:valid)
      expect(enforcement::ROLE_CACHE.get.first).to eq(:valid)

      allow(enforcement).to receive(:database_state) do
        enforcement::STATE_CACHE.set([ { phase: "unknown", enforced: false, kill_switch_bypass: nil, unavailable: true }.freeze,
          enforcement.monotonic_now + enforcement::UNAVAILABLE_CACHE_SECONDS ].freeze)
        enforced_db_state
      end
      expect(enforcement.cached_state).to include(enforced: true)
      expect(enforcement::STATE_CACHE.get.first).to include(enforced: true)

      # A sibling's verified answer is kept.
      allow(RlsDatabase).to receive(:verify_runtime!) do
        enforcement::ROLE_CACHE.set([ :invalid, enforcement.monotonic_now + enforcement::ROLE_CACHE_SECONDS ].freeze)
        true
      end
      enforcement.reset_cache!
      expect(enforcement.runtime_role_status).to eq(:valid)
      expect(enforcement::ROLE_CACHE.get.first).to eq(:invalid)

      # An unavailable answer never replaces a sibling's verified one.
      allow(RlsDatabase).to receive(:verify_runtime!) do
        enforcement::ROLE_CACHE.set([ :valid, enforcement.monotonic_now + enforcement::ROLE_CACHE_SECONDS ].freeze)
        raise ActiveRecord::ConnectionTimeoutError, "pool exhausted"
      end
      enforcement.reset_cache!
      allow(Rails.logger).to receive(:warn)
      expect(enforcement.runtime_role_status).to eq(:unavailable)
      expect(enforcement::ROLE_CACHE.get.first).to eq(:valid)
    end

    it "distinguishes verified-bad runtime role (:rls_runtime_role_invalid, cached) from transient errors (:rls_check_unavailable, cached briefly)" do
      calls = 0
      allow(RlsDatabase).to receive(:verify_runtime!) do
        calls += 1
        raise RlsDatabase::InvalidRuntimeRoleError, "BYPASSRLS role"
      end
      enforcement.reset_cache!

      expect(enforcement.live_runtime_reasons(live_company)).to eq([ :rls_runtime_role_invalid ])
      expect(enforcement.live_runtime_reasons(live_company)).to eq([ :rls_runtime_role_invalid ])
      expect(calls).to eq(1)
    end

    it "caches transient database_state errors only briefly, logs error class, reports :rls_check_unavailable, and recovers" do
      clock_offset = [ 0.0 ]
      stub_monotonic_clock(clock_offset)
      allow(Rails.logger).to receive(:warn)
      allow(enforcement).to receive(:database_state).and_call_original
      calls = 0
      allow(RlsDatabase).to receive(:table_status) do
        calls += 1
        raise ActiveRecord::ConnectionNotEstablished, "Neon connection reset" if calls == 1

        RlsTables::PROTECTED_TABLES.map { |table| { "table" => table, "enabled" => true, "forced" => true, "policy" => true } }
      end
      allow(RlsDatabase).to receive(:kill_switch).and_return(false)
      enforcement.reset_cache!

      expect(enforcement.live_runtime_reasons(live_company)).to eq([ :rls_check_unavailable ])
      expect(Rails.logger).to have_received(:warn).with(/database state unavailable: ActiveRecord::ConnectionNotEstablished/)

      expect(enforcement.live_runtime_reasons(live_company)).to eq([ :rls_check_unavailable ])
      expect(calls).to eq(1)

      # After UNAVAILABLE_CACHE_SECONDS (shorter than CACHE_SECONDS) the next call retries and recovers.
      clock_offset[0] += enforcement::UNAVAILABLE_CACHE_SECONDS + 0.5
      expect(enforcement.live_runtime_reasons(live_company)).to eq([])
      expect(calls).to eq(2)
    end

    it "throttles denial audit rows to once per (company, surface, reasons) per minute while logging telemetry every time" do
      clock_offset = [ 0.0 ]
      allow(Process).to receive(:clock_gettime).and_wrap_original do |original, *args|
        args == [ Process::CLOCK_MONOTONIC ] ? original.call(*args) + clock_offset.first : original.call(*args)
      end
      allow(PayrollTelemetry).to receive(:log).and_call_original
      enforcement.reset_cache!

      # Two identical denials within 60s -> 2 telemetry logs, 1 audit row.
      expect do
        2.times do
          enforcement.record_live_denial!(company: live_company, user: live_worker, surface: "employee_portal", reasons: [ :mfa_not_enforced ])
        end
      end.to change { AuditLog.where(action: enforcement::DENIED_ACTION).count }.by(1)
      expect(PayrollTelemetry).to have_received(:log).with(:warn, enforcement::DENIED_EVENT, anything).twice

      # Different surface writes a new audit row immediately.
      expect do
        enforcement.record_live_denial!(company: live_company, user: live_worker, surface: "view_as", reasons: [ :mfa_not_enforced ])
      end.to change { AuditLog.where(action: enforcement::DENIED_ACTION).count }.by(1)

      # Different reasons writes a new audit row immediately.
      expect do
        enforcement.record_live_denial!(company: live_company, user: live_worker, surface: "employee_portal", reasons: [ :rls_database_not_enforced ])
      end.to change { AuditLog.where(action: enforcement::DENIED_ACTION).count }.by(1)

      # Different company writes a new audit row immediately.
      other_live_company = create(:company, organization: organization, name: "Second Live Co", subdomain_slug: "second-live-g20")
      expect do
        enforcement.record_live_denial!(company: other_live_company, user: live_worker, surface: "employee_portal", reasons: [ :mfa_not_enforced ])
      end.to change { AuditLog.where(action: enforcement::DENIED_ACTION).count }.by(1)

      # After the 60s throttle window elapses, the original tuple writes a new audit row again.
      clock_offset[0] += enforcement::DENIAL_AUDIT_THROTTLE_SECONDS + 1
      expect do
        enforcement.record_live_denial!(company: live_company, user: live_worker, surface: "employee_portal", reasons: [ :mfa_not_enforced ])
      end.to change { AuditLog.where(action: enforcement::DENIED_ACTION).count }.by(1)
    end

    it "logs telemetry and warns when PostEmployeePayStubsJob runs under drift, and posts no live stubs" do
      company = live_company
      period = create(:pay_period, :committed, company: company, committed_at: 3.days.ago,
        start_date: 20.days.ago.to_date, end_date: 7.days.ago.to_date, pay_date: 2.days.ago.to_date)
      2.times do
        employee = create(:employee, company: company, updated_at: 2.days.ago)
        create(:payroll_item, pay_period: period, employee: employee, gross_pay: 1_200, net_pay: 960, payment_delivery_method: "direct_deposit")
      end
      company.client_operating_profiles.update_all(options: { "subdomain_enabled" => true, "employee_portal" => { "features" => { "stubs" => true } } })
      expect(CompanyFeatures.for(company).employee_portal_feature?(:stubs)).to be(true)

      allow(enforcement).to receive(:database_state).and_return(shadow_db_state)
      enforcement.reset_cache!
      allow(PayrollTelemetry).to receive(:log).and_call_original
      allow(EmployeeDocuments::PostPayStub).to receive(:new).and_call_original

      expect { PostEmployeePayStubsJob.perform_now }.not_to raise_error
      expect(PayrollTelemetry).to have_received(:log).with(:warn, enforcement::DENIED_EVENT,
        hash_including(surface: "pay_stub_posting", reasons: [ "rls_database_not_enforced" ])).once
      expect(EmployeeDocuments::PostPayStub).not_to have_received(:new)
      expect(EmployeeDocument.where(company: company)).to be_empty

      # Once protections return, the same items are due again.
      allow(enforcement).to receive(:database_state).and_return(enforced_db_state)
      enforcement.reset_cache!
      allow(EmployeeDocuments::PostPayStub).to receive(:new).and_return(instance_double(EmployeeDocuments::PostPayStub, call: nil))
      PostEmployeePayStubsJob.perform_now
      expect(EmployeeDocuments::PostPayStub).to have_received(:new).twice
    end

    it "logs pay stub drift for a run scoped to a live company, but not for one scoped to a demo company" do
      allow(enforcement).to receive(:database_state).and_return(shadow_db_state)
      enforcement.reset_cache!
      allow(PayrollTelemetry).to receive(:log).and_call_original

      PostEmployeePayStubsJob.perform_now(demo_company.id)
      expect(PayrollTelemetry).not_to have_received(:log).with(:warn, enforcement::DENIED_EVENT, anything)

      PostEmployeePayStubsJob.perform_now(live_company.id)
      expect(PayrollTelemetry).to have_received(:log).with(:warn, enforcement::DENIED_EVENT,
        hash_including(surface: "pay_stub_posting", company_id: live_company.id)).once
    end
  end

  describe "live employee-app paths" do
    it "allows live employee portal requests when both RLS and MFA are enforced" do
      get "/api/v1/employee/context", headers: live_context_headers
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/employee/links", headers: mfa_bearer(live_worker.clerk_id, azp: live_origin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("links").pluck("id")).to eq([ live_link.id ])
    end

    it "refuses live employee portal requests with 403 employee_app_unavailable and logs/audits when RLS is not enforced" do
      allow(enforcement).to receive(:database_state).and_return(shadow_db_state)
      enforcement.reset_cache!
      allow(PayrollTelemetry).to receive(:log).and_call_original

      expect do
        get "/api/v1/employee/context", headers: live_context_headers
      end.to change { AuditLog.where(action: enforcement::DENIED_ACTION).count }.by(1)

      expect_unavailable_403!
      expect(PayrollTelemetry).to have_received(:log).with(
        :warn,
        enforcement::DENIED_EVENT,
        hash_including(company_id: live_company.id, surface: "employee_portal", reasons: [ "rls_database_not_enforced" ])
      )
      audit = AuditLog.where(action: enforcement::DENIED_ACTION).last
      expect(audit).to have_attributes(
        company_id: live_company.id,
        organization_id: organization.id,
        user_id: live_worker.id,
        event_category: "security",
        metadata: { "surface" => "employee_portal", "reasons" => [ "rls_database_not_enforced" ] }
      )
      expect(AuditLogPresenter.new(audit).headline).to include("runtime security protections")

      # Bogus link IDs get the exact same 403 before link lookup (no enumeration).
      get "/api/v1/employee/context", headers: live_context_headers(link_id: "999999999")
      expect_unavailable_403!

      # Account-level employee routes (/links) are refused too.
      get "/api/v1/employee/links", headers: mfa_bearer(live_worker.clerk_id, azp: live_origin)
      expect_unavailable_403!
    end

    it "resolves the target company from the requested employee link without breaking demo links or non-enumeration" do
      second_live = create(:company, organization: organization, name: "Second Live Co", subdomain_slug: "second-live-g20")
      second_origin = "https://second-live-g20.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}"
      enable_employee_app!(second_live, subdomain: true)
      second_employee = create(:employee, company: second_live, first_name: "Casey", last_name: "Santos",
        email: "casey.santos@live-client.example", date_of_birth: Date.new(1992, 3, 14))
      second_link = EmployeeAccountLink.create!(user: live_worker, company: second_live, employee: second_employee, status: "active")

      EmployeeAppEarlyAccessWindow.create!(
        organization: organization,
        company_ids: [ demo_company.id ],
        expires_on: PayrollBusinessClock.today + 7,
        reason: "Demo rehearsal",
        set_by: staff
      )

      allow(enforcement).to receive(:database_state).and_return(shadow_db_state)
      ENV["REQUIRE_MFA"] = "false"
      enforcement.reset_cache!

      # Requesting second_live's link attributes the denial audit to second_live (not live_worker.company).
      expect do
        get "/api/v1/employee/context",
          headers: mfa_bearer(live_worker.clerk_id, azp: second_origin).merge("X-Employee-Link-Id" => second_link.id.to_s, "Origin" => second_origin)
      end.to change { AuditLog.where(action: enforcement::DENIED_ACTION, company_id: second_live.id).count }.by(1)
      expect_unavailable_403!

      # A bogus link ID on second_live's subdomain returns the exact same 403 (no enumeration).
      get "/api/v1/employee/context",
        headers: mfa_bearer(live_worker.clerk_id, azp: second_origin).merge("X-Employee-Link-Id" => "999999999", "Origin" => second_origin)
      expect_unavailable_403!

      # A demo-home login still opens its own demo link under early access, while targeting a live subdomain fails closed.
      get "/api/v1/employee/context",
        headers: bearer(demo_worker.clerk_id, azp: demo_origin).merge("X-Employee-Link-Id" => demo_link.id.to_s, "Origin" => demo_origin)
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/employee/links",
        headers: bearer(demo_worker.clerk_id, azp: second_origin).merge("Origin" => second_origin)
      expect_unavailable_403!
    end

    it "still refuses with 403 when the denial audit write fails, and retries the audit after a brief backoff" do
      clock_offset = [ 0.0 ]
      stub_monotonic_clock(clock_offset)
      allow(enforcement).to receive(:database_state).and_return(shadow_db_state)
      enforcement.reset_cache!
      allow(Rails.logger).to receive(:warn).and_call_original
      allow(AuditLog).to receive(:record!).and_call_original
      allow(AuditLog).to receive(:record!).with(hash_including(action: enforcement::DENIED_ACTION))
        .and_raise(ActiveRecord::ConnectionNotEstablished, "audit write failed")

      expect do
        get "/api/v1/employee/context", headers: live_context_headers
      end.not_to change { AuditLog.where(action: enforcement::DENIED_ACTION).count }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq("error" => enforcement::UNAVAILABLE_MESSAGE, "code" => enforcement::UNAVAILABLE_CODE)
      expect(Rails.logger).to have_received(:warn).with(/could not audit #{Regexp.escape(enforcement::DENIED_ACTION)}: ActiveRecord::ConnectionNotEstablished/)

      # The failed write held off retries only for the brief backoff, not the 60s throttle window.
      allow(AuditLog).to receive(:record!).and_call_original
      clock_offset[0] += enforcement::UNAVAILABLE_CACHE_SECONDS + 0.5
      expect do
        get "/api/v1/employee/context", headers: live_context_headers
      end.to change { AuditLog.where(action: enforcement::DENIED_ACTION).count }.by(1)
      expect(response).to have_http_status(:forbidden)
    end

    it "makes no audit write for a second denial inside the failure backoff" do
      clock_offset = [ 0.0 ]
      stub_monotonic_clock(clock_offset)
      allow(enforcement).to receive(:database_state).and_return(shadow_db_state)
      enforcement.reset_cache!
      allow(Rails.logger).to receive(:warn).and_call_original
      allow(AuditLog).to receive(:record!).and_call_original
      allow(AuditLog).to receive(:record!).with(hash_including(action: enforcement::DENIED_ACTION))
        .and_raise(ActiveRecord::ConnectionTimeoutError, "could not obtain a connection from the pool")

      get "/api/v1/employee/context", headers: live_context_headers
      expect_unavailable_403!
      expect(AuditLog).to have_received(:record!).with(hash_including(action: enforcement::DENIED_ACTION)).once

      clock_offset[0] += enforcement::UNAVAILABLE_CACHE_SECONDS - 0.5
      get "/api/v1/employee/context", headers: live_context_headers
      expect_unavailable_403!
      expect(AuditLog).to have_received(:record!).with(hash_including(action: enforcement::DENIED_ACTION)).once
    end

    it "refuses live employee portal requests when REQUIRE_MFA drifts off" do
      ENV["REQUIRE_MFA"] = "false"
      allow(PayrollTelemetry).to receive(:log).and_call_original

      expect do
        get "/api/v1/employee/context", headers: live_context_headers
      end.to change { AuditLog.where(action: enforcement::DENIED_ACTION).count }.by(1)

      expect_unavailable_403!
      expect(PayrollTelemetry).to have_received(:log).with(
        :warn,
        enforcement::DENIED_EVENT,
        hash_including(company_id: live_company.id, surface: "employee_portal", reasons: [ "mfa_not_enforced" ])
      )
      audit = AuditLog.where(action: enforcement::DENIED_ACTION).last
      expect(audit.metadata).to eq("surface" => "employee_portal", "reasons" => [ "mfa_not_enforced" ])
    end

    it "refuses live employee activation on a live subdomain and fails closed on invitations when drifted" do
      other_employee = create(:employee, company: live_company, first_name: "Taylor", last_name: "Cruz",
        email: "taylor.cruz@live-client.example", date_of_birth: Date.new(1990, 6, 7))
      issued = invite!(other_employee, actor: staff, delivery: "code")

      ENV["REQUIRE_MFA"] = "false"

      # Live subdomain activation returns 403 without touching the invite.
      expect do
        post_activation(activation_params(other_employee, code: issued.code), origin: live_origin)
      end.to change { AuditLog.where(action: enforcement::DENIED_ACTION).count }.by(1)
      expect_unavailable_403!
      expect(issued.link.reload.failed_activation_attempts).to eq(0)
      expect(clerk_invitations).to be_empty

      # Activation without Origin fails closed without counting failures or issuing Clerk invites.
      post_activation(activation_params(other_employee, code: issued.code))
      expect(response).to have_http_status(:unprocessable_content)
      expect(issued.link.reload.failed_activation_attempts).to eq(0)
      expect(clerk_invitations).to be_empty

      # New live-company invitations are blocked via CompanyFeatures too.
      third = create(:employee, company: live_company, first_name: "Morgan", last_name: "Lee",
        email: "morgan.lee@live-client.example", date_of_birth: Date.new(1993, 7, 8))
      expect { invite!(third, actor: staff, delivery: "code") }.to raise_error(EmployeeLinks::Error, /isn't turned on/)
    end
  end

  describe "live view-only support paths" do
    it "allows live view-as when RLS and MFA both hold" do
      get "/api/v1/auth/view_as/targets", headers: mfa_bearer(staff.clerk_id).merge("X-Company-Id" => live_company.id.to_s)
      expect(response).to have_http_status(:ok), response.body

      start_view_as!(company: live_company, target: live_employee, type: "employee")
      expect(response).to have_http_status(:created), response.body
      token = response.parsed_body.fetch("token")

      get "/api/v1/employee/context", headers: mfa_bearer(staff.clerk_id, azp: live_origin).merge(ViewAsGrant::HEADER => token)
      expect(response).to have_http_status(:ok), response.body
    end

    it "refuses live view-as targets, creation, and active sessions when RLS or MFA drifts, while still allowing grant end" do
      start_view_as!(company: live_company, target: live_employee, type: "employee")
      expect(response).to have_http_status(:created), response.body
      emp_token = response.parsed_body.fetch("token")

      start_view_as!(company: live_company, target: live_client, type: "client")
      expect(response).to have_http_status(:created), response.body
      client_token = response.parsed_body.fetch("token")

      # Drift 1: database RLS disabled
      allow(enforcement).to receive(:database_state).and_return(shadow_db_state)
      enforcement.reset_cache!

      get "/api/v1/auth/view_as/targets", headers: mfa_bearer(staff.clerk_id).merge("X-Company-Id" => live_company.id.to_s)
      expect_unavailable_403!

      start_view_as!(company: live_company, target: live_employee, type: "employee")
      expect_unavailable_403!

      get "/api/v1/employee/context", headers: mfa_bearer(staff.clerk_id, azp: live_origin).merge(ViewAsGrant::HEADER => emp_token)
      expect_unavailable_403!

      get "/api/v1/client/employees", headers: mfa_bearer(staff.clerk_id).merge(ViewAsGrant::HEADER => client_token)
      expect_unavailable_403!

      # Drift 2: RLS guard mode lowered to log
      allow(enforcement).to receive(:database_state).and_return(enforced_db_state)
      enforcement.reset_cache!
      ENV["RLS_CONTEXT_GUARD_MODE"] = "log"

      get "/api/v1/auth/view_as/targets", headers: mfa_bearer(staff.clerk_id).merge("X-Company-Id" => live_company.id.to_s)
      expect_unavailable_403!

      get "/api/v1/auth/view_as", headers: mfa_bearer(staff.clerk_id, azp: live_origin).merge(ViewAsGrant::HEADER => emp_token)
      expect_unavailable_403!

      # Drift 3: global MFA turned off
      ENV["RLS_CONTEXT_GUARD_MODE"] = "raise"
      ENV["REQUIRE_MFA"] = "false"

      expect do
        get "/api/v1/employee/context", headers: mfa_bearer(staff.clerk_id, azp: live_origin).merge(ViewAsGrant::HEADER => emp_token)
      end.to change { AuditLog.where(action: enforcement::DENIED_ACTION).count }.by(1)
      expect_unavailable_403!
      expect(AuditLog.where(action: enforcement::DENIED_ACTION).last.metadata)
        .to eq("surface" => "view_as", "reasons" => [ "mfa_not_enforced" ])

      # Staff can still cleanly end an active grant during drift.
      delete "/api/v1/auth/view_as", headers: mfa_bearer(staff.clerk_id, azp: live_origin).merge(ViewAsGrant::HEADER => emp_token)
      expect(response).to have_http_status(:no_content)
    end
  end

  describe "demo companies and staff paths stay unchanged" do
    before do
      EmployeeAppEarlyAccessWindow.create!(
        organization: organization,
        company_ids: [ demo_company.id ],
        expires_on: PayrollBusinessClock.today + 7,
        reason: "Demo rehearsal",
        set_by: staff
      )
      allow(enforcement).to receive(:database_state).and_return(shadow_db_state)
      ENV["REQUIRE_MFA"] = "false"
      enforcement.reset_cache!
    end

    it "keeps demo employee portal and demo view-as working under shadow early access even when REQUIRE_MFA is off" do
      expect(CompanyFeatures.for(demo_company).employee_portal_enabled?).to be(true)

      demo_headers = bearer(demo_worker.clerk_id, azp: demo_origin)
        .merge("X-Employee-Link-Id" => demo_link.id.to_s, "Origin" => demo_origin)
      get "/api/v1/employee/context", headers: demo_headers
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/employee/links", headers: bearer(demo_worker.clerk_id, azp: demo_origin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("links").pluck("id")).to eq([ demo_link.id ])

      get "/api/v1/auth/view_as/targets",
        headers: bearer(staff.clerk_id, fva: [ 1, -1 ]).merge("X-Company-Id" => demo_company.id.to_s)
      expect(response).to have_http_status(:ok), response.body

      post "/api/v1/auth/view_as",
        params: { target_type: "employee", target_id: demo_employee.id, reason: "Demo support check" },
        as: :json,
        headers: bearer(staff.clerk_id, fva: [ 1, -1 ]).merge("X-Company-Id" => demo_company.id.to_s)
      expect(response).to have_http_status(:created), response.body
      demo_token = response.parsed_body.fetch("token")

      get "/api/v1/employee/context",
        headers: bearer(staff.clerk_id, azp: demo_origin, fva: [ 1, -1 ]).merge(ViewAsGrant::HEADER => demo_token)
      expect(response).to have_http_status(:ok), response.body
    end

    it "keeps non-employee staff paths working when RLS and MFA drift" do
      staff_headers = bearer(staff.clerk_id).merge("X-Company-Id" => live_company.id.to_s)

      get "/api/v1/companies", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/admin/employees", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/auth/me", headers: staff_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("features", "employee_portal_enabled")).to be(false)
      expect(response.parsed_body.dig("roles", "employee_links_count")).to eq(0)
    end
  end

  describe "per-process caching and zero per-request DB query overhead" do
    let(:clock_offset) { [ 0.0 ] }

    before do
      # Exercise the real database_state / verify_runtime! code paths through SQL
      # with stubbed query results only where the test DB lacks enforced RLS, so
      # we can assert real ActiveRecord query counts.
      allow(enforcement).to receive(:database_state).and_call_original
      allow(RlsDatabase).to receive(:table_status).and_call_original
      allow(RlsDatabase).to receive(:verify_runtime!).and_call_original
      allow(Process).to receive(:clock_gettime).and_wrap_original do |original, *args|
        args == [ Process::CLOCK_MONOTONIC ] ? original.call(*args) + clock_offset.first : original.call(*args)
      end
      enforcement.reset_cache!
    end

    def count_sql_queries
      queries = []
      callback = lambda do |_name, _started, _finished, _id, payload|
        next if payload[:name] == "SCHEMA" || payload[:cached]

        queries << payload[:sql]
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
      queries
    end

    it "caches RLS status and role checks per process so repeated checks add zero DB queries until TTL expiry" do
      cold_queries = count_sql_queries { enforcement.live_runtime_reasons(live_company) }
      expect(cold_queries.size).to be >= 2
      expect(cold_queries.any? { |sql| sql.include?("pg_class") }).to be(true)
      expect(cold_queries.any? { |sql| sql.include?("pg_roles") }).to be(true)

      # Subsequent checks within TTL execute zero DB queries.
      warm_queries = count_sql_queries do
        5.times { enforcement.live_runtime_reasons(live_company) }
      end
      expect(warm_queries).to be_empty

      # After STATE_CACHE expires (CACHE_SECONDS), database_state refreshes,
      # while ROLE_CACHE (ROLE_CACHE_SECONDS) still avoids pg_roles.
      clock_offset[0] += enforcement::CACHE_SECONDS + 1
      refreshed_state_queries = count_sql_queries { enforcement.live_runtime_reasons(live_company) }
      expect(refreshed_state_queries.any? { |sql| sql.include?("pg_class") }).to be(true)
      expect(refreshed_state_queries.any? { |sql| sql.include?("pg_roles") }).to be(false)

      # After ROLE_CACHE expires (ROLE_CACHE_SECONDS), role check refreshes too.
      clock_offset[0] += enforcement::ROLE_CACHE_SECONDS + 1
      refreshed_all_queries = count_sql_queries { enforcement.live_runtime_reasons(live_company) }
      expect(refreshed_all_queries.any? { |sql| sql.include?("pg_class") }).to be(true)
      expect(refreshed_all_queries.any? { |sql| sql.include?("pg_roles") }).to be(true)
    end

    it "adds zero DB queries per employee portal request once cached" do
      # Stub database_state & verify_runtime! to return enforced while still
      # testing the real cache + request path query count.
      allow(enforcement).to receive(:database_state).and_return(enforced_db_state)
      allow(RlsDatabase).to receive(:verify_runtime!).and_return(true)
      enforcement.reset_cache!

      # First request warms STATE_CACHE and ROLE_CACHE.
      get "/api/v1/employee/context", headers: live_context_headers
      expect(response).to have_http_status(:ok), response.body

      expect(enforcement).to have_received(:database_state).once
      expect(RlsDatabase).to have_received(:verify_runtime!).once

      # Second request in production mode vs baseline with production gate off
      # must run the exact same SQL count and zero catalog/role checks.
      prod_queries = count_sql_queries do
        get "/api/v1/employee/context", headers: live_context_headers
        expect(response).to have_http_status(:ok), response.body
      end

      allow(Rails.env).to receive(:production?).and_return(false)
      non_prod_queries = count_sql_queries do
        get "/api/v1/employee/context", headers: live_context_headers
        expect(response).to have_http_status(:ok), response.body
      end

      expect(prod_queries.size).to eq(non_prod_queries.size)
      expect(prod_queries.none? { |sql| sql.match?(/pg_class|pg_policy|pg_roles|rls_kill_switch/) }).to be(true)
      expect(enforcement).to have_received(:database_state).once
      expect(RlsDatabase).to have_received(:verify_runtime!).once
    end
  end
end
