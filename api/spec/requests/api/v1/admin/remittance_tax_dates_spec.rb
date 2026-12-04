# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Staff tax deposit dates", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:actor) { create(:user, company:, organization: company.organization, role: "org_admin") }
  let(:path) { "/api/v1/admin/payroll_liability_center" }
  let(:estimates_key) { RemittanceEstimateReadiness::KEY }
  let(:key) { RemittanceTaxDepositDates::SWITCH_KEY }
  let(:treasury) { PayrollLiabilityPostingService::US_TREASURY }
  let(:drt) { PayrollLiabilityPostingService::GUAM_DRT }
  let!(:run) { post_payroll(company, pay_date: "2026-12-31", start_date: "2026-12-16", end_date: "2026-12-28") }

  around do |example|
    with_env = ENV["E2E_TEST_MODE"]
    ENV["E2E_TEST_MODE"] = "true"
    travel_to(Time.utc(2027, 1, 8, 3)) { example.run }
  ensure
    ENV["E2E_TEST_MODE"] = with_env
  end

  def headers(target = company, user = actor)
    { "X-E2E-User-Email" => user.email, "X-Company-Id" => target.id.to_s }
  end

  def post_payroll(target, pay_date:, start_date:, end_date:, **item_attrs)
    period = create(:pay_period, :committed, company: target, pay_date:, start_date:, end_date:)
    employee = create(:employee, company: target)
    create(:payroll_item, company: target, pay_period: period, employee:, withholding_tax: 3_000, social_security_tax: 3_000, **item_attrs)
    PayrollLiabilityPostingService.post!(pay_period: period)
    period
  end

  def enable_estimates(target = company, user = actor)
    schedule = create(:company_pay_schedule, company: target, confirmed_by: user)
    ModuleSwitch.turn_on!(target, estimates_key, actor: user, expected_id: nil,
      checks: { "pay_schedule" => schedule.id, "counting_rule" => "Synthetic approval", "earlier_terms" => {} })
  end

  def enable_tax(target = company, user = actor, expected_id: nil)
    ModuleSwitch.turn_on!(target, key, actor: user, expected_id:, checks: { "deposit_schedule" => "Reviewed synthetic schedule" })
  end

  def estimates
    get "#{path}/estimates", headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.dig("remittance_estimates", "rows")
  end

  def save_date(period: run, authority: treasury, date: "2027-01-15", **inputs)
    post "#{path}/due_date", headers: headers, params: {
      payroll_liability_obligation: { pay_period_id: period.id, authority:, due_date: date, **inputs }
    }, as: :json
  end

  def audits
    AuditLog.where(action: "payroll_liability_obligation_due_dates#updated")
  end

  def tax_row(rows, authority, period = run)
    rows.find { |row| row["authority"] == authority && row["pay_period_id"] == period.id }
  end

  it "reproduces the switch-off baseline byte for byte and preserves the manual write/audit path" do
    enable_estimates
    create(:federal_deposit_schedule_determination, :reviewed, company:)
    save_date
    expect(response).to have_http_status(:ok)
    legacy_saved_response = response.body
    expect(audits.sole.metadata).to eq("changed_fields" => [ "due_date" ], "before_values" => { "due_date" => nil },
      "after_values" => { "due_date" => "2027-01-15" }, "pay_period_id" => run.id)

    legacy_rows = estimates
    legacy_estimates_response = response.body
    expect(tax_row(legacy_rows, treasury)).to include("review_reasons" => [ "tax_deposits_out_of_scope" ])
    expect(legacy_rows.none? { |row| row.key?("tax_deposit_date") }).to be(true)

    ModuleSwitch.turn_on!(company, RemittanceQueueQuery::SWITCH_KEY, actor: actor, expected_id: nil)
    get "/api/v1/admin/remittance_queue", headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    legacy_queue_response = response.body

    activation = enable_tax
    expect(tax_row(estimates, treasury)).to include("typed_due_on" => "2027-01-15",
      "tax_deposit_date" => include("due_on" => "2027-01-15", "draft" => false))
    ModuleSwitch.turn_off!(company, key, actor: actor, expected_id: activation.id, reason: "Synthetic switch-off")

    estimates
    expect(response.body).to eq(legacy_estimates_response)
    get "/api/v1/admin/remittance_queue", headers: headers, as: :json
    expect(response.body).to eq(legacy_queue_response)
    save_date
    expect(response.body).to eq(legacy_saved_response)
    expect(audits.count).to eq(1)
    save_date(tax_date_activation_id: activation.id, date: "2027-01-14")
    expect(response).to have_http_status(:conflict)
    expect(audits.count).to eq(1)
  end

  it "proposes a draft Form 500 date, keeps a firm date separate and audits explicit acceptance" do
    enable_estimates
    activation = enable_tax
    create(:federal_deposit_schedule_determination, :reviewed, company:)
    save_date(date: "2027-01-12")
    expect(response).to have_http_status(:ok)

    expect { @rows = estimates }.not_to change(PayrollLiabilityObligationDueDate, :count)
    expect(tax_row(@rows, treasury)).to include("typed_due_on" => "2027-01-12", "review_reasons" => [],
      "tax_deposit_date" => include("due_on" => "2027-01-15", "draft" => false))
    expect(tax_row(@rows, drt)).to include("typed_due_on" => nil,
      "tax_deposit_date" => include("due_on" => "2027-01-15", "draft" => true, "rule" => "monthly"))

    save_date(tax_date_activation_id: activation.id)
    expect(response).to have_http_status(:conflict)
    expect(PayrollLiabilityObligationDueDate.sole.due_date).to eq(Date.new(2027, 1, 12))

    save_date(authority: drt, date: "2027-01-14", tax_date_activation_id: activation.id)
    expect(response).to have_http_status(:conflict)
    expect {
      save_date(authority: drt, tax_date_activation_id: activation.id)
    }.to change(PayrollLiabilityObligationDueDate, :count).by(1)
      .and change(audits, :count).by(1)
    expect(response).to have_http_status(:ok), response.body
    expect(PayrollLiabilityObligationDueDate.find_by!(authority: drt)).to have_attributes(
      company_id: company.id, updated_by_id: actor.id, due_date: Date.new(2027, 1, 15))
    expect(audits.order(:id).last.metadata.fetch("accepted_tax_deposit_date")).to include(
      "due_on" => "2027-01-15", "draft" => true, "activation_id" => activation.id)
    expect { save_date(authority: drt, tax_date_activation_id: activation.id) }.not_to change(audits, :count)
    expect(response).to have_http_status(:ok)
  end

  it "requires a determination for the check's tax year and ignores an unconfirmed review" do
    enable_estimates
    enable_tax
    create(:federal_deposit_schedule_determination, :reviewed, company:)
    january = post_payroll(company, pay_date: "2027-01-06", start_date: "2027-01-01", end_date: "2027-01-05")
    create(:federal_deposit_schedule_determination, company:, tax_year: 2027, filed_total: "60000")

    expect(tax_row(estimates, treasury, january).fetch("tax_deposit_date")).to include("status" => "needs_determination")
    FederalDepositScheduleDetermination.find_by!(company:, tax_year: 2027)
      .update!(reviewed_by: actor, reviewed_at: Time.current)
    expect(tax_row(estimates, treasury, january).fetch("tax_deposit_date")).to include("due_on" => "2027-01-13", "rule" => "semiweekly")
  end

  it "uses the recorded check date when it differs from the run payday" do
    enable_estimates
    enable_tax
    create(:federal_deposit_schedule_determination, :reviewed, company:)
    paid_early = post_payroll(company, pay_date: "2026-10-02", start_date: "2026-09-16", end_date: "2026-09-28",
      check_date: "2026-09-30")

    expect(tax_row(estimates, treasury, paid_early).fetch("tax_deposit_date")).to include("due_on" => "2026-10-15")
  end

  it "rejects stale acceptance across off and on even when the date still matches" do
    enable_estimates
    old = enable_tax
    ModuleSwitch.turn_off!(company, key, actor: actor, expected_id: old.id, reason: "Synthetic reset")
    enable_tax(expected_id: old.id)

    expect { save_date(authority: drt, tax_date_activation_id: old.id) }.not_to change(PayrollLiabilityObligationDueDate, :count)
    expect(response).to have_http_status(:conflict)
  end

  it "enriches only accessible live companies with R4 on in the firm queue" do
    enable_estimates
    enable_tax
    ModuleSwitch.turn_on!(company, RemittanceQueueQuery::SWITCH_KEY, actor: actor, expected_id: nil)
    create(:federal_deposit_schedule_determination, :reviewed, company:)

    foreign = create(:company)
    foreign_actor = create(:user, company: foreign, organization: foreign.organization, role: "org_admin")
    enable_estimates(foreign, foreign_actor)
    enable_tax(foreign, foreign_actor)
    foreign_period = post_payroll(foreign, pay_date: "2026-12-31", start_date: "2026-12-16", end_date: "2026-12-28")
    ModuleSwitch.turn_on!(foreign, RemittanceQueueQuery::SWITCH_KEY, actor: foreign_actor, expected_id: nil)

    get "/api/v1/admin/remittance_queue", headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("data").pluck("company_id").uniq).to eq([ company.id ])
    expect(response.parsed_body.fetch("data").map { |row| row.dig("tax_deposit_date", "draft") }).to contain_exactly(true, false)

    get "#{path}/estimates", headers: headers(foreign), as: :json
    expect(response).to have_http_status(:not_found)
    expect { save_date(period: foreign_period, tax_date_activation_id: 1) }
      .not_to change(PayrollLiabilityObligationDueDate, :count)
    expect(response).to have_http_status(:not_found)

    client = create(:user, :with_client_assignment, company:, organization: company.organization, role: "client")
    get "#{path}/estimates", headers: headers(company, client), as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "omits R4 from a demo company's estimates despite a retained switch" do
    demo = create(:company, demo: true)
    reviewer = create(:user, company: demo, organization: demo.organization, role: "org_admin")
    enable_estimates(demo, reviewer)
    activation = enable_tax(demo, reviewer)
    demo_run = post_payroll(demo, pay_date: "2026-12-31", start_date: "2026-12-16", end_date: "2026-12-28")

    get "#{path}/estimates", headers: headers(demo, reviewer), as: :json
    expect(response).to have_http_status(:ok), response.body
    row = tax_row(response.parsed_body.dig("remittance_estimates", "rows"), drt, demo_run)
    expect(row).to include("review_reasons" => [ "tax_deposits_out_of_scope" ])
    expect(row).not_to have_key("tax_deposit_date")
    post "#{path}/due_date", headers: headers(demo, reviewer), params: {
      payroll_liability_obligation: { pay_period_id: demo_run.id, authority: drt, due_date: "2027-01-15",
                                      tax_date_activation_id: activation.id }
    }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(PayrollLiabilityObligationDueDate.where(company: demo)).to be_empty
  end
end
