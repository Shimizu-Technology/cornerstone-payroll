# frozen_string_literal: true

require "rails_helper"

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
end
