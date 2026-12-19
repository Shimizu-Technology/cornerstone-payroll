# frozen_string_literal: true

require "rails_helper"

# p3.09 (#882) reversible review batches stay off for a real company, like
# clock rules, until timekeeping.clock_rules is on for it (AP-1). A real
# company that has gone live on Phone clock keeps the p2.09 bulk review (one
# decision per shift) but gets no batch record, list or undo.
RSpec.describe "Review batches stay demo-only for a real Phone clock company", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Real Batches Co", payroll_environment: "live", subdomain_slug: "real-batches-co")
  end
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_rb_owner") }
  let!(:manager) { create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_rb_manager") }
  let!(:employee) { create(:employee, company: company, department: nil, first_name: "Dana", last_name: "Lim") }
  let!(:worker_user) { create(:user, role: :portal_employee, organization: organization, company: company, clerk_id: "user_rb_dana") }
  let!(:link) { EmployeeAccountLink.create!(user: worker_user, company: company, employee: employee, status: "active") }
  let(:session_claims) { { "sub" => "user_admin", "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }
  let(:readiness) { ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" } }

  around do |example|
    travel_to(guam.local(2026, 12, 15, 9, 0))
    example.run
  ensure
    travel_back
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    CompanyAssignment.create!(user: manager, company: company, granted_by: org_admin)

    TenantScope.with_company(company.id) do
      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: org_admin, note: "Client approved the wording",
        expected_version: Timekeeping::PolicySettings.for(company).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam", source: "operator_confirmed",
        confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: Time.current,
        notes: "Confirmed Sunday Guam workweek", effective_on: Date.new(2026, 1, 1)
      )
      ModuleSwitch.turn_on!(company, ModuleSwitch::PHONE_CLOCK_KEY, actor: org_admin, expected_id: nil,
        checks: readiness, session_claims: session_claims)
    end

    post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "Front Office", code: "FRONT" }.to_json, headers: staff_headers
    group_id = response.parsed_body.dig("review_group", "id")
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{group_id}/reviewers", params: { user_id: manager.id }.to_json, headers: staff_headers
    expect(response).to have_http_status(:created), response.body

    TenantScope.with_company(company.id) do
      assignments = Timekeeping::Assignments.new
      auth = ->(_locked) { org_admin }
      @site = TimekeepingSite.find(assignments.create_site!(company: company, params: { name: "Front Office", code: "FO" }, authorize: auth)[:id])
      @desk = TimekeepingWorkCategory.find(assignments.create_work_category!(company: company, params: { name: "Desk", code: "DK" }, authorize: auth)[:id])
      assignments.assign_worker!(company: company, employee_id: employee.id,
        params: { site_ids: [ @site.id ], primary_site_id: @site.id, work_category_ids: [ @desk.id ], review_group_id: group_id },
        authorize: auth)
    end
  end

  def staff_headers(user = org_admin)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge("X-Company-Id" => company.id.to_s, "X-Organization-Id" => organization.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def phone_headers
    bearer(worker_user.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def completed_shift!
    travel_to(guam.local(2026, 12, 15, 9, 0))
    post "/api/v1/employee/clock/in", params: { action_key: "rb-in", site_id: @site.id.to_s, work_category_id: @desk.id.to_s }.to_json,
      headers: phone_headers
    expect(response).to have_http_status(:created), response.body
    shift_id = response.parsed_body.dig("shift", "id")
    travel_to(guam.local(2026, 12, 15, 13, 0))
    post "/api/v1/employee/clock/out", params: { action_key: "rb-out" }.to_json, headers: phone_headers
    expect(response).to have_http_status(:ok), response.body
    shift_id
  end

  def batch_count
    TenantScope.with_company(company.id) { TimekeepingReviewBatch.where(company_id: company.id).count }
  end

  it "answers 404 review_batches_switched_off on the batch list and undo, and never writes a batch" do
    expect(company.demo?).to be(false)
    expect(ModuleSwitch.on?(company, Timekeeping::PhoneClock::SWITCH_KEY)).to be(true)

    get "/api/v1/admin/timekeeping_reviews/batches", headers: staff_headers(manager)
    expect(response).to have_http_status(:not_found), response.body
    expect(response.parsed_body["code"]).to eq("review_batches_switched_off")

    post "/api/v1/admin/timekeeping_reviews/batches/1/undo", params: { action_key: "rb-undo", reason: "Recheck" }.to_json,
      headers: staff_headers(manager)
    expect(response).to have_http_status(:not_found), response.body
    expect(response.parsed_body["code"]).to eq("review_batches_switched_off")
    expect(batch_count).to eq(0)
  end

  it "keeps the one-decision-per-shift bulk review, with no batch and no review-source change" do
    shift_id = completed_shift!
    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager)
    expect(response).to have_http_status(:ok), response.body
    revision = response.parsed_body.fetch("shifts").find { |row| row["id"] == shift_id }.fetch("source_revision")
    expect(response.parsed_body["review_batches_available"]).to be(false)

    post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
      params: {
        action_key: "rb-bulk", review_status: "approved", reason: "Verified",
        items: [ { shift_id: shift_id, expected_correction_revision: revision["correction_revision"],
                   expected_decision_number: revision["decision_number"], expected_revision_token: revision["revision_token"] } ]
      }.to_json,
      headers: staff_headers(manager)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).not_to have_key("batch")
    expect(response.parsed_body["summary"]).to include("requested" => 1, "saved" => 1, "refused" => 0)

    TenantScope.with_company(company.id) do
      decision = TimekeepingShiftReviewDecision.find_by!(company_id: company.id, shift_id: shift_id)
      expect(decision).to have_attributes(review_status: "approved", decision_source: "manual", review_batch_id: nil)
    end
    expect(batch_count).to eq(0)
  end

  it "saves a single approval as a plain manual decision with no undoable batch while clock rules is off" do
    shift_id = completed_shift!
    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager)
    revision = response.parsed_body.fetch("shifts").find { |row| row["id"] == shift_id }.fetch("source_revision")
    post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions",
      params: { action_key: "rb-single", review_status: "approved", expected_correction_revision: revision["correction_revision"],
                expected_decision_number: revision["decision_number"], expected_revision_token: revision["revision_token"] }.to_json,
      headers: staff_headers(manager)
    expect(response).to have_http_status(:created), response.body
    expect(response.parsed_body).not_to have_key("review_batch")
    expect(response.parsed_body.dig("decision", "decision_source")).to eq("manual")
    expect(batch_count).to eq(0)
  end

  it "allows up to 100 shifts per bulk review on the one-decision-per-shift path too" do
    post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
      params: { action_key: "rb-too-many", review_status: "approved", reason: "Too many",
                items: Array.new(101) { |index| { shift_id: index + 1 } } }.to_json,
      headers: staff_headers(manager)
    expect(response).to have_http_status(:unprocessable_content), response.body
    expect(response.parsed_body["error"]).to eq("Select between 1 and 100 shifts.")
  end

  it "keeps the per-row refusals of the p2.09 bulk review when the reviewer has lost their last review group" do
    shift_id = completed_shift!
    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager)
    revision = response.parsed_body.fetch("shifts").find { |row| row["id"] == shift_id }.fetch("source_revision")
    TenantScope.with_company(company.id) do
      TimekeepingReviewGroupReviewer.where(company_id: company.id, user_id: manager.id).update_all(
        status: "revoked", revoked_at: Time.current, revoked_by_user_id: org_admin.id
      )
    end

    post "/api/v1/admin/timekeeping_reviews/bulk_decisions",
      params: {
        action_key: "rb-lost-group", review_status: "approved", reason: "Verified",
        items: [ { shift_id: shift_id, expected_correction_revision: revision["correction_revision"],
                   expected_decision_number: revision["decision_number"], expected_revision_token: revision["revision_token"] } ]
      }.to_json,
      headers: staff_headers(manager)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).not_to have_key("batch")
    expect(response.parsed_body["results"].sole).to include("outcome" => "refused", "code" => "reviewer_scope_required")
    expect(batch_count).to eq(0)
  end
end
