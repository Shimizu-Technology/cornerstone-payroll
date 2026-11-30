# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Staff remittance estimates", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:actor) do
    create(:user, company: company, role: "org_admin", clerk_id: "user_remittance_staff",
      last_active_at: 1.day.ago, last_session_id_digest: Digest::SHA256.hexdigest("sess_previous"))
  end
  let(:caller) { actor }
  let(:issuer) { "https://payroll-r1.clerk.accounts.dev" }
  let(:origin) { "https://payroll.example.test" }
  let(:signing_key) { OpenSSL::PKey::RSA.generate(2048) }
  let(:jwk) { JWT::JWK.new(signing_key) }
  let(:path) { "/api/v1/admin/payroll_liability_center/estimates" }
  let(:run) { create(:pay_period, :committed, company: company, start_date: "2026-12-01", end_date: "2026-12-15", pay_date: "2026-12-20") }
  let(:authority) { PayrollLiabilityPostingService::RETIREMENT_ADMINISTRATOR }

  around do |example|
    previous = ENV["REQUIRE_MFA"]
    ENV["REQUIRE_MFA"] = "true"
    travel_to(Time.utc(2026, 12, 30, 3)) { example.run }
  ensure
    ENV["REQUIRE_MFA"] = previous
  end

  before do
    verifier = ClerkTokenVerifier.new(
      env: { "CLERK_ISSUER" => issuer, "CLERK_AUTHORIZED_PARTIES" => origin },
      cache: ActiveSupport::Cache::MemoryStore.new,
      http_get: ->(*) { [ 200, { "keys" => [ jwk.export.deep_stringify_keys ] } ] }
    )
    allow(ClerkTokenVerifier).to receive(:new).and_return(verifier)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
  end

  def headers(company_id: company.id, fva: [ 5, 2 ])
    claims = { sub: caller.clerk_id, iss: issuer, azp: origin, exp: 5.minutes.from_now.to_i,
      sid: "sess_remittance_synthetic", fva: fva, two_factor_enabled: true }
    token = JWT.encode(claims, signing_key, "RS256", kid: jwk.kid)
    { "Authorization" => "Bearer #{token}", "X-Company-Id" => company_id.to_s }
  end

  def activate
    schedule = create(:company_pay_schedule, company: company, confirmed_by: actor)
    worker = create(:employee, company: company)
    create(:payroll_item, company: company, pay_period: run, employee: worker, retirement_payment: 100)
    PayrollLiabilityPostingService.post!(pay_period: run, actor: actor)
    ModuleSwitch.turn_on!(company, "payroll.remittance_estimates", actor: actor, expected_id: nil, checks: {
      "pay_schedule" => schedule.id, "counting_rule" => "Synthetic calendar approval",
      "earlier_terms" => { authority => "no_earlier_term" }
    })
  end

  def writes_during
    writes = []
    subscriber = ->(_name, _start, _finish, _id, payload) do
      command = payload.fetch(:sql).strip
      match = command.match(/\b(INSERT\s+INTO|UPDATE|DELETE\s+FROM)\s+"?([a-z_]\w*)"?/i)
      # Exclude SELECT ... FOR UPDATE locks and count writes in data-modifying CTEs.
      writes << [ match[1].upcase, match[2] ] if match && !command.match?(/\bFOR\s+UPDATE\b/i)
    end
    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { yield }
    writes
  end

  it "allows only the activity/session update and sign-in security audit from a real Clerk session" do
    activate
    before = actor.reload.attributes
    latest_audit = AuditLog.maximum(:id)
    auth = headers
    writes = writes_during { get path, headers: auth }

    expect(response).to have_http_status(:ok), response.body
    expect(response.headers.fetch("Cache-Control")).to include("no-store")
    estimate = response.parsed_body.dig("remittance_estimates", "rows").sole
    expect(estimate).to include("estimated_latest_on" => "2026-12-25")
    expect(writes).to eq([ [ "UPDATE", "users" ], [ "INSERT INTO", "audit_logs" ] ])
    expect(actor.reload.attributes.reject { |key, value| value == before[key] }).to eq(
      "last_active_at" => Time.current, "last_login_at" => Time.current,
      "last_session_id_digest" => Digest::SHA256.hexdigest("sess_remittance_synthetic")
    )
    expect(AuditLog.where(id: (latest_audit + 1)..).sole)
      .to have_attributes(action: "authentication#signed_in", event_category: "security", user_id: actor.id)

    expect(writes_during { get path, headers: auth }).to be_empty
    expect(response).to have_http_status(:ok)
  end

  it "runs the MFA denial before the read and only writes its security audit" do
    activate
    auth = headers(fva: [ 5, -1 ])
    before = actor.reload.attributes
    expect(writes_during { get path, headers: auth }).to eq([ [ "INSERT INTO", "audit_logs" ] ])
    expect(actor.reload.attributes).to eq(before)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "mfa_required")
    expect(AuditLog.where(action: "authentication#mfa_required_denied").sole.event_category).to eq("security")
  end

  it "returns 404 when off or for the wrong company" do
    get path, headers: headers
    expect(response).to have_http_status(:not_found)
    activate
    get path, headers: headers(company_id: create(:company, organization: company.organization).id)
    expect(response).to have_http_status(:not_found)
    get path, headers: headers(company_id: create(:company).id)
    expect(response).to have_http_status(:not_found)
  end

  context "with a client identity" do
    let(:caller) { create(:user, :with_client_assignment, company: company, role: "client", clerk_id: "user_remittance_client") }

    it "denies an assigned client access even when the switch is on" do
      activate
      get path, headers: headers
      expect(response).to have_http_status(:forbidden)
    end
  end

  it "requires a confirmed automatic schedule and an explicit terms review for every listed recipient" do
    schedule = create(:company_pay_schedule, company: company, confirmed_by: actor,
      pay_date_rule: "days_after_period_end", pay_date_offset_days: 9, confirmation_status: "needs_confirmation")
    worker = create(:employee, company: company)
    create(:payroll_item, company: company, pay_period: run, employee: worker, retirement_payment: 100)
    PayrollLiabilityPostingService.post!(pay_period: run, actor: actor)
    modules = "/api/v1/admin/companies/#{company.id}/module_switches"
    key = "payroll.remittance_estimates"
    auth = headers
    checks = { pay_schedule: schedule.id, counting_rule: "Synthetic approval", earlier_terms: {} }
    params = { key: key, on: true, expected_id: nil, checks: checks }

    get modules, headers: auth
    item = response.parsed_body.fetch("modules").find { |row| row["key"] == key }
    expect(item.fetch("activation_blocker")).to be_present
    patch modules, params: params, headers: auth, as: :json
    expect(response).to have_http_status(:unprocessable_content)

    schedule.update!(confirmation_status: "confirmed")
    get modules, headers: auth
    item = response.parsed_body.fetch("modules").find { |row| row["key"] == key }
    expect(item).to include("activation_blocker" => nil)
    expect(item.fetch("remittance_readiness")).to include("schedule_id" => schedule.id,
      "statutory_cap_warning" => true, "recipients" => [ authority ])
    patch modules, params: params, headers: auth, as: :json
    expect(response).to have_http_status(:unprocessable_content)

    checks[:earlier_terms] = { authority => "earlier_term_applies" }
    patch modules, params: params, headers: auth, as: :json
    expect(response).to have_http_status(:ok)
    get path, headers: auth
    estimate = response.parsed_body.dig("remittance_estimates", "rows").sole
    expect(estimate).to include("estimated_latest_on" => nil, "review_reasons" => [ "earlier_term_applies" ])
  end

  it "keeps the main Center available after a projection failure" do
    activate
    allow(RemittanceEstimateProjection).to receive(:new).and_raise(ArgumentError, "Synthetic projection failure")
    expect { get path, headers: headers }.to raise_error(ArgumentError, "Synthetic projection failure")
    get "/api/v1/admin/payroll_liability_center", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("payroll_liability_center", "obligations").sole).to include("authority" => authority)
  end
end
