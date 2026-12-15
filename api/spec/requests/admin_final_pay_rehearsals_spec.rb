# frozen_string_literal: true

require "rails_helper"
require "csv"

RSpec.describe "Admin final pay rehearsals (p3.11 / #884)", type: :request do
  include EmployeeLinkHelpers
  include NativeTimePayFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { native_pay_company!(organization: organization) }
  let(:admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_p311r_admin")
  end
  let(:setup) { native_pay_setup!(company, admin) }
  let(:ana) { native_pay_employee!(company, admin, setup[:group], first_name: "Ana", pay_rate: 20) }
  let(:guam) { Time.find_zone!("Pacific/Guam") }

  around do |example|
    travel_to(guam.local(2026, 12, 20, 9)) { example.run }
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    ensure_verified_test_tax_years(2026)
    setup
    authorize_native_pay!(company, admin)
    approved_native_shifts!(company: company, employee: ana, admin: admin, setup: setup, dates: (7..11).map { |day| Date.new(2026, 12, day) })
    TenantScope.with_company(company.id) do
      EmployeeStatusTransitionService.terminate!(employee: ana.reload, actor: admin,
        attributes: { effective_date: "2026-12-11", last_worked_on: "2026-12-11", reason_category: "involuntary" })
    end
  end

  let(:run) do
    final = native_pay_period!(company, run_purpose: "final")
    TenantScope.with_company(company.id) do
      final.payroll_items.create!(company: company, employee: ana, employment_type: "hourly", pay_rate: 20, payment_delivery_method: "paper_check")
    end
    apply_native_time!(final, admin)
    calculate_native_period!(final, admin)
    final.reload
  end

  def headers(user = admin, target_company: company)
    { "X-Company-Id" => target_company.id.to_s, "X-Organization-Id" => target_company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json" }.merge(bearer(user.clerk_id))
  end

  def base
    "/api/v1/admin/employees/#{ana.id}/final_pay_rehearsals"
  end

  def body
    response.parsed_body
  end

  def create_rehearsal!
    post base, params: { pay_period_id: run.id, separation_kind: "discharge" }.to_json, headers: headers
    expect(response).to have_http_status(:created), response.body
    body.dig("final_pay_rehearsal", "id")
  end

  it "calculates the rehearsal from pre-separation time, replays it and records delivery evidence" do
    id = create_rehearsal!
    expect(response.headers["Cache-Control"]).to include("no-store")
    rehearsal = body.fetch("final_pay_rehearsal")
    expect(rehearsal).to include("status" => "calculated", "rehearsal_only" => true, "disburses_money" => false,
      "separated_on" => "2026-12-11")
    expect(rehearsal["calculation"]).to include("earned_gross_cents" => 80_000)
    expect(rehearsal["deadline"]).to include("rule_key" => "discharge_next_business_day", "deadline_on" => "2026-12-14")

    post base, params: { pay_period_id: run.id, separation_kind: "discharge" }.to_json, headers: headers
    expect(response).to have_http_status(:ok)
    expect(body).to include("replayed" => true)

    post "#{base}/#{id}/delivery", headers: headers,
      params: { method: "paper_check", delivered_at: guam.local(2026, 12, 14, 15).iso8601, reference: "CHK-1042" }.to_json
    expect(response).to have_http_status(:ok), response.body
    expect(body.dig("final_pay_rehearsal", "delivery")).to include("on_time" => true, "method" => "paper_check")
    expect(body.dig("final_pay_rehearsal", "events").map { |event| event["event_type"] }).to eq(%w[calculated delivery_recorded])

    get base, headers: headers
    expect(body["final_pay_rehearsals"].map { |row| row["id"] }).to eq([ id ])
    get "#{base}/#{id}", headers: headers
    expect(body.dig("final_pay_rehearsal", "status")).to eq("delivered")
  end

  it "walks a disputed final pay through both notices, the unconditional conceded payment and an explicit resolution" do
    id = create_rehearsal!
    post "#{base}/#{id}/dispute", headers: headers,
      params: { total_claimed_cents: 100_000, conceded_amount_cents: 80_000, unconditional: true }.to_json
    expect(response).to have_http_status(:ok), response.body
    expect(body.dig("final_pay_rehearsal", "dispute")).to include("disputed_open_amount_cents" => 20_000, "open_amount_status" => "open")

    post "#{base}/#{id}/resolution", headers: headers,
      params: { resolution_kind: "paid_in_full", note: "Remaining wages paid after review", reference: "Case 55" }.to_json
    expect(response).to have_http_status(:unprocessable_content)
    expect(body).to include("code" => "dispute_compliance_incomplete")
    expect(body.dig("details", "missing")).to eq(%w[worker_notice director_of_labor_notice conceded_wages_paid])

    post "#{base}/#{id}/conceded_payment", headers: headers,
      params: { amount_cents: 80_000, method: "paper_check", delivered_at: guam.local(2026, 12, 14, 12).iso8601, reference: "CHK-2001",
                unconditional: true, release_required: true }.to_json
    expect(response).to have_http_status(:unprocessable_content)
    expect(body).to include("code" => "conditional_payment_refused")

    %w[worker director_of_labor].each do |recipient|
      post "#{base}/#{id}/notices", headers: headers,
        params: { recipient: recipient, recorded_at: guam.local(2026, 12, 14, 10).iso8601, reference: "Letter #{recipient}" }.to_json
      expect(response).to have_http_status(:ok), response.body
    end
    post "#{base}/#{id}/conceded_payment", headers: headers,
      params: { amount_cents: 80_000, method: "paper_check", delivered_at: guam.local(2026, 12, 14, 12).iso8601, reference: "CHK-2001",
                unconditional: true }.to_json
    expect(response).to have_http_status(:ok), response.body
    expect(body.dig("final_pay_rehearsal", "dispute", "compliance")).to eq("missing" => [], "conceded_paid_on_time" => true, "complete" => true)
    expect(body.dig("final_pay_rehearsal", "dispute", "disputed_open_amount_cents")).to eq(20_000)
    expect(body.dig("final_pay_rehearsal", "status")).to eq("disputed_open")

    post "#{base}/#{id}/resolution", headers: headers,
      params: { resolution_kind: "paid_in_full", note: "Remaining wages paid after review", reference: "Case 55" }.to_json
    expect(response).to have_http_status(:ok), response.body
    expect(body.dig("final_pay_rehearsal", "dispute", "open_amount_status")).to eq("resolved")
    expect(AuditLog.where(record_type: "TimekeepingFinalPayRehearsal", record_id: id).pluck(:action)).to include(
      "final_pay_rehearsal.calculated", "final_pay_rehearsal.dispute_opened", "final_pay_rehearsal.resolved")

    # An accountant without client management can read and export the company
    # audit log, so it shows that each step happened but never a pay figure.
    accountant = create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_p311r_accountant")
    CompanyAssignment.create!(user: accountant, company: company)
    figures = %w[100000 80000 20000 earned_gross_cents total_claimed_cents conceded_amount_cents disputed_open_amount_cents amount_cents]
    get "/api/v1/admin/audit_logs", params: { per_page: 100 }, headers: headers(accountant)
    expect(response).to have_http_status(:ok), response.body
    rows = body.fetch("data").select { |row| row["record_type"] == "TimekeepingFinalPayRehearsal" }
    expect(rows.map { |row| row["action"] }).to include("final_pay_rehearsal.dispute_opened", "final_pay_rehearsal.conceded_payment_recorded")
    figures.each { |figure| expect(rows.to_json).not_to include(figure) }

    get "/api/v1/admin/audit_logs/export", headers: headers(accountant)
    expect(response).to have_http_status(:ok), response.body
    exported = CSV.parse(response.body, headers: true).select { |row| row.to_h.values.any? { |value| value.to_s.start_with?("final_pay_rehearsal.") } }
    expect(exported.size).to be >= 6
    figures.each { |figure| expect(exported.map(&:to_h).to_json).not_to include(figure) }
  end

  it "accepts only a real boolean, or exactly \"true\" or \"false\", for unconditional and release_required" do
    id = create_rehearsal!
    [ "no", "unknown", "1", 1, nil ].each do |value|
      post "#{base}/#{id}/dispute", headers: headers,
        params: { total_claimed_cents: 100_000, conceded_amount_cents: 80_000, unconditional: value }.to_json
      expect(response).to have_http_status(:unprocessable_content), "unconditional: #{value.inspect}"
      expect(body["code"]).to eq(value.nil? ? "conditional_payment_refused" : "invalid_boolean")
    end
    [ "unknown", nil ].each do |value|
      post "#{base}/#{id}/dispute", headers: headers,
        params: { total_claimed_cents: 100_000, conceded_amount_cents: 80_000, unconditional: true, release_required: value }.to_json
      expect(response).to have_http_status(:unprocessable_content), "release_required: #{value.inspect}"
      expect(body["code"]).to eq("invalid_boolean")
    end
    post "#{base}/#{id}/dispute", headers: headers,
      params: { total_claimed_cents: 100_000, conceded_amount_cents: 80_000, unconditional: "true", release_required: "false" }.to_json
    expect(response).to have_http_status(:ok), response.body

    conceded = { amount_cents: 80_000, method: "paper_check", delivered_at: guam.local(2026, 12, 14, 12).iso8601, reference: "CHK-2001" }
    [ { unconditional: "no" }, { unconditional: "unknown" }, { unconditional: true, release_required: "no" },
      { unconditional: true, release_required: "unknown" }, { unconditional: true, release_required: 1 },
      { unconditional: true, release_required: nil } ].each do |flags|
      post "#{base}/#{id}/conceded_payment", headers: headers, params: conceded.merge(flags).to_json
      expect(response).to have_http_status(:unprocessable_content), flags.inspect
      expect(body["code"]).to eq("invalid_boolean"), flags.inspect
    end
    get "#{base}/#{id}", headers: headers
    expect(body.dig("final_pay_rehearsal", "dispute", "compliance", "missing")).to include("conceded_wages_paid")
  end

  it "answers 404 when the phone clock is off and for a company that is not a demo company" do
    id = create_rehearsal!
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_off!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: admin, expected_id: setup[:activation].id,
        reason: "Switch off the rehearsal")
    end
    get base, headers: headers
    expect(response).to have_http_status(:not_found)
    expect(body["code"]).to eq("module_switched_off")
    get "#{base}/#{id}", headers: headers
    expect(response).to have_http_status(:not_found)
    post "#{base}/#{id}/delivery", params: {}.to_json, headers: headers
    expect(response).to have_http_status(:not_found)

    real = create(:company, organization: organization, name: "Real Client", payroll_environment: "live")
    real_worker = TenantScope.as_system(reason: "p3.11 real client fixture") { create(:employee, :hourly, company: real, department: nil) }
    get "/api/v1/admin/employees/#{real_worker.id}/final_pay_rehearsals", headers: headers(target_company: real)
    expect(response).to have_http_status(:not_found)
    get "/api/v1/admin/employees/#{real_worker.id}/separation_preview", headers: headers(target_company: real),
      params: { effective_date: "2026-12-11", separation_kind: "discharge" }
    expect(response).to have_http_status(:not_found)
    expect(TimekeepingFinalPayRehearsal.unscoped.where(company_id: real.id)).to be_empty
  end

  it "does not show a rehearsal to another company's administrator" do
    id = create_rehearsal!
    other_org = create(:organization)
    other = native_pay_company!(organization: other_org, name: "Other Demo Kitchen")
    other_admin = create(:user, role: :org_admin, organization: other_org, company: other, clerk_id: "user_p311r_other")
    native_pay_setup!(other, other_admin)
    get "#{base}/#{id}", headers: headers(other_admin, target_company: other)
    expect(response).to have_http_status(:not_found)
    get "#{base}/#{id}", headers: headers(other_admin, target_company: company)
    expect(response.status).to be_in([ 403, 404 ])
    expect(response.body).not_to include("earned_gross_cents")
  end

  it "reports plain errors for a bad kind, a missing run and a worker not on the run" do
    post base, params: { pay_period_id: run.id, separation_kind: "layoff" }.to_json, headers: headers
    expect(response).to have_http_status(:unprocessable_content)
    expect(body["code"]).to eq("invalid_separation_kind")
    post base, params: { pay_period_id: 0, separation_kind: "discharge" }.to_json, headers: headers
    expect(response).to have_http_status(:not_found)
    expect(body["code"]).to eq("pay_period_not_found")
    get "#{base}/0", headers: headers
    expect(response).to have_http_status(:not_found)
    get "/api/v1/admin/employees/#{ana.id}/separation_preview", headers: headers, params: { effective_date: "not-a-date", separation_kind: "discharge" }
    expect(response).to have_http_status(:unprocessable_content)
    expect(body["code"]).to eq("invalid_date")
  end

  describe "a worker in the path must own the rehearsal" do
    let(:ben) { native_pay_employee!(company, admin, setup[:group], first_name: "Ben", pay_rate: 20) }

    # Ana and Ben are both on one calculated final payroll, each with a rehearsal.
    def both_rehearsals!
      approved_native_shifts!(company: company, employee: ben, admin: admin, setup: setup, dates: (7..11).map { |day| Date.new(2026, 12, day) })
      TenantScope.with_company(company.id) do
        EmployeeStatusTransitionService.terminate!(employee: ben.reload, actor: admin,
          attributes: { effective_date: "2026-12-11", last_worked_on: "2026-12-11", reason_category: "involuntary" })
      end
      final = native_pay_period!(company, run_purpose: "final")
      TenantScope.with_company(company.id) do
        [ ana, ben ].each do |worker|
          final.payroll_items.create!(company: company, employee: worker, employment_type: "hourly", pay_rate: 20, payment_delivery_method: "paper_check")
        end
      end
      apply_native_time!(final, admin)
      calculate_native_period!(final, admin)
      TenantScope.with_company(company.id) do
        service = Timekeeping::FinalPayRehearsal.new(company: company, actor: admin)
        [ ana, ben ].map { |worker| service.create!(employee_id: worker.id, pay_period_id: final.id, separation_kind: "discharge").rehearsal }
      end
    end

    it "answers 404 for another worker's rehearsal or an unknown worker on every member write, leaving the rehearsal untouched" do
      _ana_rehearsal, bens = both_rehearsals!
      delivered_at = guam.local(2026, 12, 14, 12).iso8601
      writes = {
        "delivery" => { method: "paper_check", delivered_at: delivered_at, reference: "CHK-77" },
        "dispute" => { total_claimed_cents: 100_000, conceded_amount_cents: 80_000, unconditional: true },
        "notices" => { recipient: "worker", recorded_at: delivered_at, reference: "Letter 1" },
        "conceded_payment" => { amount_cents: 80_000, method: "paper_check", delivered_at: delivered_at, reference: "CHK-78", unconditional: true },
        "resolution" => { resolution_kind: "paid_in_full", note: "Remaining wages paid after review", reference: "Case 55" }
      }

      [ ana.id, 0 ].each do |wrong_worker_id|
        writes.each do |endpoint, params|
          post "/api/v1/admin/employees/#{wrong_worker_id}/final_pay_rehearsals/#{bens.id}/#{endpoint}", params: params.to_json, headers: headers
          expect(response).to have_http_status(:not_found), "#{endpoint} as worker #{wrong_worker_id}: #{response.body}"
          expect(body["code"]).to eq("rehearsal_not_found")
        end
      end
      expect(bens.reload).to have_attributes(status: "calculated", delivered_at: nil, disputed_at: nil)
      expect(bens.events.pluck(:event_type)).to eq([ "calculated" ])
      expect(AuditLog.where(record_type: "TimekeepingFinalPayRehearsal", record_id: bens.id).pluck(:action)).to eq([ "final_pay_rehearsal.calculated" ])

      post "/api/v1/admin/employees/#{ben.id}/final_pay_rehearsals/#{bens.id}/delivery", params: writes["delivery"].to_json, headers: headers
      expect(response).to have_http_status(:ok), response.body
    end
  end

  describe "access revoked after the request was authorized" do
    it "refuses to commit when the administrator loses access before the locked write" do
      run
      allow(ModuleSwitch).to receive(:with_open_locks).and_wrap_original do |original, *args, **options, &block|
        User.where(id: admin.id).update_all(active: false)
        original.call(*args, **options, &block)
      end

      post base, params: { pay_period_id: run.id, separation_kind: "discharge" }.to_json, headers: headers

      expect(response).to have_http_status(:forbidden)
      expect(body["code"]).to eq("company_context_unavailable")
      expect(TimekeepingFinalPayRehearsal.unscoped.where(company_id: company.id)).to be_empty
      expect(TimekeepingFinalPayRehearsalEvent.unscoped.where(company_id: company.id)).to be_empty
    end
  end

  describe "the dark gate answers before any input is read" do
    let(:real) { create(:company, organization: organization, name: "Real Client", payroll_environment: "live") }

    def expect_switched_off(target_company)
      real_id = 987_654
      calls = [
        [ :post, "/api/v1/admin/employees/#{real_id}/final_pay_rehearsals", { pay_period_id: "nope", separation_kind: "layoff", notice_given_at: "garbage" } ],
        [ :get, "/api/v1/admin/employees/#{real_id}/separation_preview", { effective_date: "garbage", separation_kind: "layoff" } ],
        [ :post, "/api/v1/admin/employees/#{real_id}/final_pay_rehearsals/#{real_id}/delivery", { method: "cash", delivered_at: "garbage" } ],
        [ :post, "/api/v1/admin/employees/#{real_id}/final_pay_rehearsals/#{real_id}/dispute", { total_claimed_cents: "x" } ],
        [ :post, "/api/v1/admin/employees/#{real_id}/final_pay_rehearsals/#{real_id}/notices", { recipient: "nobody", recorded_at: "garbage" } ],
        [ :post, "/api/v1/admin/employees/#{real_id}/final_pay_rehearsals/#{real_id}/conceded_payment", { amount_cents: "x" } ],
        [ :post, "/api/v1/admin/employees/#{real_id}/final_pay_rehearsals/#{real_id}/resolution", { resolution_kind: "x" } ],
        [ :get, "/api/v1/admin/employees/#{real_id}/final_pay_rehearsals/#{real_id}", {} ],
        [ :get, "/api/v1/admin/employees/#{real_id}/final_pay_rehearsals", {} ]
      ]
      calls.each do |verb, path, params|
        if verb == :get
          get path, params: params, headers: headers(target_company: target_company)
        else
          post path, params: params.to_json, headers: headers(target_company: target_company)
        end
        expect(response).to have_http_status(:not_found), "#{verb} #{path}: #{response.body}"
        expect(body["code"]).to eq("module_switched_off"), "#{verb} #{path}: #{response.body}"
        expect(response.body).not_to match(/gross|net_pay|_cents|pay_rate|wage|claimed|conceded/i), "#{verb} #{path}: #{response.body}"
      end
    end

    it "is a 404 module_switched_off for a company that is not a demo company, even for bad input and unknown workers" do
      expect_switched_off(real)
    end

    it "is a 404 module_switched_off for a real company with the phone clock and cutoff controls on (#1308, #1320), even for bad input" do
      owner = create(:user, role: :org_admin, organization: organization, company: real, clerk_id: "user_p311r_real_owner")
      TenantScope.with_company(real.id) do
        Timekeeping::PolicySettings.record_wording_approval!(company: real, actor: owner, note: "Client approved the wording",
          expected_version: Timekeeping::PolicySettings.for(real).version,
          expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
        CompanyWorkweek.create!(
          company: real, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", source: "operator_confirmed",
          confirmation_status: "confirmed", confirmed_by: owner, confirmed_at: Time.current,
          notes: "Confirmed Sunday Guam workweek", effective_on: Date.new(2026, 1, 1)
        )
        ModuleSwitch.turn_on!(real, ModuleSwitch::PHONE_CLOCK_KEY, actor: owner, expected_id: nil,
          checks: ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" },
          session_claims: { "sub" => "user_admin", "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true })
        ModuleSwitch.turn_on!(real, ModuleSwitch::CUTOFF_CONTROLS_KEY, actor: owner, expected_id: nil)
        expect(ModuleSwitch.on?(real, ModuleSwitch::PHONE_CLOCK_KEY)).to be(true)
        expect(ModuleSwitch.on?(real, ModuleSwitch::CUTOFF_CONTROLS_KEY)).to be(true)
        expect(Timekeeping::FinalPayRehearsal.enabled_for?(real)).to be(false)
      end
      expect_switched_off(real)
    end

    it "is a 404 module_switched_off with the phone clock switched off, even for bad input and unknown workers" do
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_off!(company, Timekeeping::ShiftReview::SWITCH_KEY, actor: admin, expected_id: setup[:activation].id,
          reason: "Switch off the rehearsal")
      end
      expect_switched_off(company)
    end
  end

  describe "a dispute where nothing is conceded" do
    it "resolves after both notices and refuses a conceded payment that has nothing to pay" do
      id = create_rehearsal!
      post "#{base}/#{id}/dispute", headers: headers, params: { total_claimed_cents: 50_000, conceded_amount_cents: 0, unconditional: true }.to_json
      expect(response).to have_http_status(:ok), response.body
      expect(body.dig("final_pay_rehearsal", "dispute", "compliance", "missing")).to eq(%w[worker_notice director_of_labor_notice])

      %w[worker director_of_labor].each do |recipient|
        post "#{base}/#{id}/notices", headers: headers,
          params: { recipient: recipient, recorded_at: guam.local(2026, 12, 14, 10).iso8601, reference: "Letter #{recipient}" }.to_json
        expect(response).to have_http_status(:ok), response.body
      end
      post "#{base}/#{id}/conceded_payment", headers: headers,
        params: { amount_cents: 0, method: "paper_check", delivered_at: guam.local(2026, 12, 14, 12).iso8601, reference: "CHK-0", unconditional: true }.to_json
      expect(response).to have_http_status(:unprocessable_content)
      expect(body["code"]).to eq("no_conceded_wages")

      post "#{base}/#{id}/resolution", headers: headers,
        params: { resolution_kind: "determined_not_owed", note: "Nothing further is owed after review", reference: "Case 56" }.to_json
      expect(response).to have_http_status(:ok), response.body
      expect(body.dig("final_pay_rehearsal", "dispute", "conceded_payment")).to be_nil
      expect(body.dig("final_pay_rehearsal", "status")).to eq("resolved")
    end
  end
end
