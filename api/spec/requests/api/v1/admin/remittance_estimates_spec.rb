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
  let(:modules_path) { "/api/v1/admin/companies/#{company.id}/module_switches" }
  let(:key) { RemittanceEstimateReadiness::KEY }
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
    claims = { sub: caller.clerk_id, iss: issuer, azp: origin, iat: Time.current.to_i, exp: 5.minutes.from_now.to_i,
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

  describe "an estimate next to a blank due date" do
    let(:display_path) { "/api/v1/admin/payroll_liability_center/due_date_context" }
    let(:display_params) { { display: "true", pay_period_id: run.id, authority: } }

    it "reads the existing estimate with just the estimates module on" do
      get display_path, headers: headers, params: display_params
      expect(response).to have_http_status(:not_found)

      activate
      get display_path, headers: headers, params: display_params
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("estimated_latest_on" => "2026-12-25")
      expect(PayrollLiabilityObligationDueDate.where(pay_period: run)).to be_empty
    end

    it "does not follow a pay period into another company or firm" do
      activate
      [ company.organization, create(:organization) ].each do |organization|
        other_run = create(:pay_period, :committed, company: create(:company, organization:))
        get display_path, headers: headers, params: display_params.merge(pay_period_id: other_run.id)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to eq({})
        get display_path, headers: headers(company_id: other_run.company_id), params: display_params
        expect(response).to have_http_status(:not_found)
      end
    end

    context "with a view-only client" do
      let(:caller) { create(:user, :with_client_assignment, company:, role: "client", clerk_id: "user_date_viewer") }

      it "denies the staff endpoint" do
        caller.update!(client_access_level: "viewer")
        activate
        get display_path, headers: headers, params: display_params
        expect(response).to have_http_status(:forbidden)
      end
    end

    context "with an employee identity" do
      let(:caller) { create(:user, company:, role: "employee", clerk_id: "user_date_employee") }

      it "denies the staff endpoint" do
        activate
        get display_path, headers: headers, params: display_params
        expect(response).to have_http_status(:not_found)
      end
    end
  end

  it "returns 404 for an active view-as session even when estimates are enabled" do
    actor.update!(role: "super_admin", view_as_allowed: true)
    activate
    client = create(:user, :with_client_assignment, company: company, role: "client")
    auth = headers(fva: [ 0, 0 ])
    post "/api/v1/auth/view_as", headers: auth, params: {
      target_type: "client", target_id: client.id, reason: "Review synthetic client experience."
    }, as: :json
    expect(response).to have_http_status(:created), response.body

    get path, headers: auth.merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).to include("code" => "view_as_unavailable")
  end

  it "keeps practice copies off even if an activation exists" do
    activate
    company.update!(payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
      migration_source_company: create(:company, organization: company.organization), migration_rehearsal_status: "ready")
    get modules_path, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("practice_copy" => true)
    expect(response.parsed_body.fetch("modules").find { |row| row["key"] == key }).to include("on" => false)

    get path, headers: headers
    expect(response).to have_http_status(:not_found)
  end

  it "turns on with zero recipients in JSON and returns 404 after turning off through the API" do
    schedule = create(:company_pay_schedule, company: company, confirmed_by: actor)
    auth = headers
    patch modules_path, params: { key: key, on: true, expected_id: nil, checks: {
      pay_schedule: schedule.id, counting_rule: "Synthetic approval", earlier_terms: {}
    } }, headers: auth, as: :json
    expect(response).to have_http_status(:ok), response.body
    activation = CompanyModuleSwitch.open.find_by!(company: company, key: key)
    expect(activation.checks.find { |check| check["key"] == "pay_schedule" }).to include("schedule_id" => schedule.id)

    get path, headers: auth
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("remittance_estimates", "rows")).to be_empty

    patch modules_path, params: { key: key, on: false, expected_id: activation.id, reason: "Pause estimates" }, headers: auth, as: :json
    expect(response).to have_http_status(:ok), response.body
    get path, headers: auth
    expect(response).to have_http_status(:not_found)
  end

  it "accepts mixed-case recipients and lists default order payees separately at turn-on" do
    schedule = create(:company_pay_schedule, company: company, confirmed_by: actor)
    worker = create(:employee, company: company)
    item = create(:payroll_item, company: company, pay_period: run, employee: worker)
    posting = PayrollLiabilityPosting.create!(company: company, pay_period: run, liability_date: run.pay_date,
      posted_at: Time.current, posting_type: "commit", idempotency_key: "mixed-recipients")
    recipients = { "ASC Trust" => "retirement_employee", "Aflac" => "benefit_employee",
      "Benefit provider" => "benefit_employee", "Child support agency" => "child_support", "Garnishment payee" => "garnishment" }
    recipients.each do |name, category|
      posting.entries.create!(company: company, payroll_item: item, authority: name, category: category, amount: 25, component_key: name)
    end

    get modules_path, headers: headers
    item = response.parsed_body.fetch("modules").find { |row| row["key"] == key }
    expect(item.fetch("remittance_readiness")).to include(
      "recipients" => contain_exactly("ASC Trust", "Aflac", "Benefit provider"),
      "generic_order_recipients" => contain_exactly("Child support agency", "Garnishment payee")
    )
    # Simulate a collation that returns title-case Aflac before uppercase ASC.
    allow_any_instance_of(RemittanceEstimateReadiness).to receive(:reviewable_recipients).and_return([ "Aflac", "ASC Trust", "Benefit provider" ])
    patch modules_path, params: { key: key, on: true, expected_id: nil, checks: {
      pay_schedule: schedule.id, counting_rule: "Synthetic approval",
      earlier_terms: { "ASC Trust" => "no_earlier_term", "Aflac" => "no_earlier_term", "Benefit provider" => "no_earlier_term" }
    } }, headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body

    get path, headers: headers
    rows = response.parsed_body.dig("remittance_estimates", "rows").index_by { |row| row.fetch("authority") }
    expect(rows.fetch("Benefit provider").fetch("review_reasons")).to be_empty
    expect(rows.fetch("Child support agency").fetch("review_reasons")).to eq([ "recipient_terms_unreviewed" ])
    expect(rows.fetch("Garnishment payee").fetch("review_reasons")).to eq([ "recipient_terms_unreviewed" ])
  end

  it "counts uncovered deductions by committed period and leaves them out of obligations" do
    activate
    type = company.deduction_types.create!(name: "Example union dues", category: "post_tax", sub_category: "other")
    second = create(:pay_period, :committed, company: company, start_date: "2026-11-16", end_date: "2026-11-30", pay_date: "2026-12-05")
    items = [ run.payroll_items.sole, create(:payroll_item, company: company, pay_period: run, employee: create(:employee, company: company)),
      create(:payroll_item, company: company, pay_period: second, employee: run.payroll_items.first.employee) ]
    items.each { |item| item.payroll_item_deductions.create!(deduction_type: type, label: type.name, amount: 15, category: type.category) }

    get path, headers: headers
    expect(response).to have_http_status(:ok)
    estimates = response.parsed_body.fetch("remittance_estimates")
    expect(estimates.fetch("rows").sole).to include("authority" => authority)
    expect(estimates.fetch("uncovered_deductions")).to eq([ { "label" => type.name, "amount" => 45.0, "period_count" => 2 } ])
  end

  it "pages open balances while skipping settled history before loading evidence" do
    activate
    historical = create(:pay_period, :committed, company: company)
    posting = PayrollLiabilityPosting.create!(company: company, pay_period: historical, liability_date: historical.pay_date,
      posted_at: Time.current, posting_type: "commit", idempotency_key: "synthetic-history")
    entries = 600.times.map do |i|
      { company_id: company.id, payroll_liability_posting_id: posting.id, category: "retirement_employee",
        amount: 25, authority: format("Historical %03d", i), component_key: "history-#{i}" }
    end
    ids = PayrollLiabilityEntry.insert_all!(entries, returning: %w[id]).rows.flatten
    check = create(:non_employee_check, company: company, amount: 25 * 545,
      payment_method: "ach", confirmation_number: "EXAMPLE-HISTORY", paid_at: Time.current, paid_by: actor)
    PayrollLiabilityCheckAllocation.insert_all!(ids.first(545).map do |id|
      { company_id: company.id, payroll_liability_entry_id: id, non_employee_check_id: check.id, amount: 25 }
    end)

    allow_any_instance_of(RemittanceEvidenceReader).to receive(:remittance_dates) do |_, allocation_ids|
      expect(allocation_ids).to be_empty
      {}
    end
    get path, headers: headers
    expect(response).to have_http_status(:ok), response.body
    first = response.parsed_body.fetch("remittance_estimates")
    expect(first.fetch("rows").pluck("authority")).to eq([ authority ] + (545..593).map { |i| "Historical #{i}" })
    expect(first.fetch("coverage")).to include("total" => 1)
    expect(first.fetch("pagination")).to eq("page" => 1, "next_page" => 2)

    get path, params: { page: 2 }, headers: headers
    expect(response).to have_http_status(:ok), response.body
    second = response.parsed_body.fetch("remittance_estimates")
    expect(second.fetch("rows").pluck("authority")).to eq((594..599).map { |i| "Historical #{i}" })
    expect(second.fetch("pagination")).to eq("page" => 2, "next_page" => nil)
  end

  it "reports a canceled query and restores the connection settings" do
    activate
    ApplicationRecord.with_connection do |connection|
      original_timeout = connection.select_value("SHOW statement_timeout")
      allow_any_instance_of(RemittanceEstimateProjection).to receive(:call) do
        expect(connection.select_value("SHOW transaction_read_only")).to eq("on")
        expect(connection.select_value("SHOW statement_timeout")).to eq("5s")
        connection.execute("SET LOCAL statement_timeout = '1ms'")
        connection.execute("SELECT pg_sleep(0.1)")
      end

      get path, headers: headers
      expect(response).to have_http_status(:service_unavailable), response.body
      expect(response.parsed_body).to include("code" => "remittance_estimates_timeout")
      expect(connection.select_value("SHOW statement_timeout")).to eq(original_timeout)
      expect(connection.select_value("SHOW transaction_read_only")).to eq("off")
    end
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
      pay_date_rule: "days_after_period_end", pay_date_offset_days: 7, confirmation_status: "needs_confirmation")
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
      "statutory_cap_warning" => false, "recipients" => [ authority ])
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
