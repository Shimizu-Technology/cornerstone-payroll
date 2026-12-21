# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin payroll source freshness (p2.10 / #849)", type: :request do
  include EmployeeLinkHelpers
  include PayrollSourceFreshnessFixture
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let(:company) { native_company!(organization: organization) }
  let(:other_company) { create(:company, organization: other_organization, name: "Other Live Co") }
  let(:admin) { create(:user, role: :admin, organization: organization, company: company, name: "Avery Admin", clerk_id: "user_p210_admin") }
  let(:accountant) do
    create(:user, role: :accountant, organization: organization, company: company, name: "Ash Accountant", clerk_id: "user_p210_accountant")
  end
  let(:cross_org_admin) do
    create(:user, role: :org_admin, organization: other_organization, company: other_company, name: "Cross Org", clerk_id: "user_p210_cross")
  end
  let(:employee) { native_employee!(company) }
  let(:activation) { native_activation!(company, admin) }
  let(:subject_row) { clock_subject!(company, employee) }
  let(:period) do
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 5))
    calculated_native_period!(company: company, employee: employee, actor: admin)
  end

  before do
    ensure_verified_test_tax_years(2026)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 11, 18, 9)
    run = period
    [ accountant, cross_org_admin ].each(&:id)
    TenantScope.with_company(company.id) { lifecycle(run, admin).approve! }
  end

  def staff_headers(user, target_company: company, **claims)
    {
      "X-Company-Id" => target_company.id.to_s,
      "X-Organization-Id" => target_company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json"
    }.merge(bearer(user.clerk_id, **claims))
  end

  def next_regular!
    TenantScope.with_company(company.id) do
      create(:pay_period, company: company, start_date: Date.new(2026, 11, 18), end_date: Date.new(2026, 12, 1),
        pay_date: Date.new(2026, 12, 4), status: "draft")
    end
  end

  def current_digest
    get path, headers: staff_headers(admin)
    response.parsed_body.dig("source_freshness", "expected_source_digest")
  end

  def path = "/api/v1/admin/pay_periods/#{period.id}/source_freshness"

  def change_time!
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 12))
  end

  def plan_params(digest, **overrides)
    { expected_source_digest: digest, paying_path: "next_regular_payroll", deliver_by: "2026-12-04",
      reason: "Pay the late Thursday shift on the next regular payroll" }.merge(overrides).to_json
  end

  it "shows payroll staff the approval binding with no-store caching" do
    get path, headers: staff_headers(accountant)

    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body.fetch("source_freshness")).to include(
      "applies" => true, "state" => "fresh", "stage" => "staff_approval", "commit_allowed" => true,
      "spanning_started_on" => "2026-11-01", "material_ended_on" => "2026-11-17", "spanning_ended_on" => "2026-11-21"
    )
  end

  it "returns a structured 409 conflict from commit after a material time change" do
    change_time!

    post "/api/v1/admin/pay_periods/#{period.id}/commit", headers: staff_headers(admin), params: {}.to_json

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "payroll_source_changed")
    expect(response.parsed_body["error"]).to include("Time changed after Cornerstone approval")
    expect(response.parsed_body["details"]).to include("stage" => "staff_approval", "change_count" => 1)
    expect(period.reload.status).to eq("approved")
  end

  it "lets an admin record a timely plan, then commit succeeds and the plan shows as awaiting delivery" do
    change_time!
    get path, headers: staff_headers(admin)
    payload = response.parsed_body.fetch("source_freshness")
    expect(payload).to include("state" => "stale", "disposition_allowed" => true, "latest_deliver_by" => "2026-12-04")

    post "#{path}/dispositions", headers: staff_headers(admin), params: plan_params(payload.fetch("expected_source_digest"))

    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig("source_freshness", "state")).to eq("covered")
    expect(AuditLog.where(action: "payroll_source.late_correction_disposition")).to exist

    post "/api/v1/admin/pay_periods/#{period.id}/commit", headers: staff_headers(admin), params: {}.to_json
    expect(response).to have_http_status(:ok)

    get path, headers: staff_headers(admin)
    payload = response.parsed_body.fetch("source_freshness")
    expect(payload).to include("state" => "fresh", "release_allowed" => true, "awaiting_delivery_count" => 1)
    expect(payload["accepted_corrections_awaiting_delivery"].first).to include("label" => "Late time correction",
      "paying_path_label" => "Next regular payroll")
  end

  it "refuses a plan from payroll staff without admin approval authority" do
    change_time!
    get path, headers: staff_headers(accountant)
    digest = response.parsed_body.dig("source_freshness", "expected_source_digest")

    post "#{path}/dispositions", headers: staff_headers(accountant), params: plan_params(digest)

    expect(response).to have_http_status(:forbidden)
    expect(PayrollLateCorrectionDisposition.count).to eq(0)
  end

  it "returns 409 when time changed again since the operator loaded the changes" do
    change_time!
    get path, headers: staff_headers(admin)
    digest = response.parsed_body.dig("source_freshness", "expected_source_digest")
    native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 11, 13))

    post "#{path}/dispositions", headers: staff_headers(admin), params: plan_params(digest)

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "payroll_source_changed_again")
  end

  it "rejects an untimely plan with plain guidance" do
    change_time!
    get path, headers: staff_headers(admin)
    digest = response.parsed_body.dig("source_freshness", "expected_source_digest")

    post "#{path}/dispositions", headers: staff_headers(admin), params: plan_params(digest, deliver_by: "2027-01-15")

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("next regular payday (Dec 4, 2026) or sooner")
  end

  it "refuses a plan during a Sign in as session" do
    change_time!
    get path, headers: staff_headers(admin)
    digest = response.parsed_body.dig("source_freshness", "expected_source_digest")
    allow(Current).to receive(:view_as_grant).and_return(double("ViewAsGrant", present?: true, company_id: company.id))

    post "#{path}/dispositions", headers: staff_headers(admin), params: plan_params(digest)

    expect(response).to have_http_status(:forbidden)
    expect(PayrollLateCorrectionDisposition.count).to eq(0)
  end

  it "does not reveal another organization's pay run" do
    get path, headers: staff_headers(cross_org_admin, target_company: other_company)

    expect(response).to have_http_status(:not_found)
    expect(response.body).not_to include(employee.full_name)
  end

  it "reports not applicable for a client without native time" do
    worker = create(:employee, :hourly, company: other_company, department: nil, pay_rate: 20)
    plain = TenantScope.with_company(other_company.id) do
      create(:pay_period, company: other_company, status: "draft").tap do |row|
        row.payroll_items.create!(company: other_company, employee: worker, employment_type: "hourly", pay_rate: 20, hours_worked: 10)
      end
    end

    get "/api/v1/admin/pay_periods/#{plain.id}/source_freshness", headers: staff_headers(cross_org_admin, target_company: other_company)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("source_freshness")).to eq("applies" => false, "state" => "not_applicable",
      "accepted_corrections_awaiting_delivery" => [], "awaiting_delivery_count" => 0,
      "hold_rule" => PayrollSourceFreshness.hold_rule)
  end

  it "records the chosen paying payroll and offers it as an eligible target" do
    change_time!
    target = next_regular!
    get path, headers: staff_headers(admin)
    payload = response.parsed_body.fetch("source_freshness")
    expect(payload["eligible_target_pay_periods"]).to contain_exactly(include("id" => target.id, "paying_path" => "next_regular_payroll"))

    post "#{path}/dispositions", headers: staff_headers(admin),
      params: plan_params(payload.fetch("expected_source_digest"), target_pay_period_id: target.id)

    expect(response).to have_http_status(:created)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(PayrollLateCorrectionDisposition.last.target_pay_period_id).to eq(target.id)
    expect(response.parsed_body.dig("source_freshness", "accepted_corrections_awaiting_delivery", 0, "target_pay_period", "id")).to eq(target.id)
  end

  it "refuses a plan from a Clerk impersonation session" do
    change_time!
    digest = current_digest

    post "#{path}/dispositions", headers: staff_headers(admin, act: { "sub" => "user_support" }), params: plan_params(digest)

    expect(response).to have_http_status(:forbidden)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(PayrollLateCorrectionDisposition.count).to eq(0)
  end

  describe "linking the paying payroll later" do
    let(:disposition) do
      change_time!
      post "#{path}/dispositions", headers: staff_headers(admin), params: plan_params(current_digest)
      PayrollLateCorrectionDisposition.find(response.parsed_body.fetch("disposition_id"))
    end
    let(:link_path) { "#{path}/dispositions/#{disposition.id}/deliveries" }

    it "lets an admin link a payroll created after the plan, audited and not cached" do
      target = next_regular!

      post link_path, headers: staff_headers(admin), params: { target_pay_period_id: target.id }.to_json

      expect(response).to have_http_status(:created)
      expect(response.headers["Cache-Control"]).to include("no-store")
      delivery = PayrollLateCorrectionDelivery.find(response.parsed_body.fetch("delivery_id"))
      expect(delivery).to have_attributes(target_pay_period_id: target.id, linked_by_id: admin.id)
      expect(response.parsed_body.dig("source_freshness", "dispositions", 0, "target_pay_period", "id")).to eq(target.id)
      expect(AuditLog.where(action: "payroll_source.late_correction_delivery", record_id: delivery.id)).to exist
    end

    it "explains a missing or ineligible payroll" do
      post link_path, headers: staff_headers(admin), params: {}.to_json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Choose the payroll that pays this change.")

      post link_path, headers: staff_headers(admin), params: { target_pay_period_id: period.id }.to_json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(PayrollLateCorrectionDelivery.count).to eq(0)
    end

    it "refuses payroll staff without approval authority, Sign in as and Clerk impersonation" do
      target = next_regular!
      params = { target_pay_period_id: target.id }.to_json

      post link_path, headers: staff_headers(accountant), params: params
      expect(response).to have_http_status(:forbidden)

      post link_path, headers: staff_headers(admin, act: { "sub" => "user_support" }), params: params
      expect(response).to have_http_status(:forbidden)

      allow(Current).to receive(:view_as_grant).and_return(double("ViewAsGrant", present?: true, company_id: company.id))
      post link_path, headers: staff_headers(admin), params: params
      expect(response).to have_http_status(:forbidden)
      expect(PayrollLateCorrectionDelivery.count).to eq(0)
    end

    it "does not link another organization's plan" do
      post link_path, headers: staff_headers(cross_org_admin, target_company: other_company),
        params: { target_pay_period_id: next_regular!.id }.to_json

      expect(response).to have_http_status(:not_found)
      expect(PayrollLateCorrectionDelivery.count).to eq(0)
    end
  end
end
