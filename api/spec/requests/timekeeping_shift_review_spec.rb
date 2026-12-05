# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin timekeeping shift review and corrections", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let(:home_company) { create(:company, organization: organization, name: "Home Live Co", payroll_environment: "live") }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Review Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-review-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-review-demo" })
  end
  let(:other_demo_company) do
    create(:company,
      organization: other_organization,
      name: "Other Review Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "other-review-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-review-demo" })
  end

  let(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_rev_org_admin")
  end
  let(:manager_north) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true, name: "Marco North", clerk_id: "user_rev_mgr_north")
  end
  let(:manager_south) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true, name: "Sofia South", clerk_id: "user_rev_mgr_south")
  end
  let(:unassigned_manager) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true, name: "Uma Unassigned", clerk_id: "user_rev_mgr_unassigned")
  end
  let(:plain_accountant) do
    create(:user, role: :accountant, organization: organization, company: home_company, explicit_company_assignments: true, name: "Pat Plain", clerk_id: "user_rev_acct_plain")
  end
  let(:client_manager) do
    create(:user, role: :client, client_access_level: "manager", organization: organization, company: company, name: "Carla Client", email: "carla.rev@demo-clock.example", clerk_id: "user_rev_client")
  end
  let(:cross_org_admin) do
    create(:user, role: :org_admin, organization: other_organization, company: other_demo_company, name: "Cross Org", clerk_id: "user_rev_cross_org")
  end

  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", employment_type: "hourly") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos", employment_type: "hourly") }
  let(:worker_a) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz", email: "ana.rev@demo-clock.example", clerk_id: "user_rev_worker_a")
  end
  let(:worker_b) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ben Santos", email: "ben.rev@demo-clock.example", clerk_id: "user_rev_worker_b")
  end
  let!(:link_a) { EmployeeAccountLink.create!(user: worker_a, company: company, employee: employee_a, status: "active") }
  let!(:link_b) { EmployeeAccountLink.create!(user: worker_b, company: company, employee: employee_b, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "ana.rev@demo-clock.example,ben.rev@demo-clock.example,carla.rev@demo-clock.example,maya.cross@demo-clock.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    enable_employee_app!(other_demo_company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)

    CompanyAssignment.create!(user: manager_north, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: manager_south, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: unassigned_manager, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: plain_accountant, company: company, granted_by: org_admin, client_management: false)

    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1),
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: org_admin,
        confirmed_at: Time.current,
        notes: "Confirmed Sunday Guam workweek for rehearsal"
      )
      EmployeeWorkProfile.create!(
        company: company,
        employee: employee_a,
        effective_on: Date.new(2026, 1, 1),
        pay_basis: "hourly",
        overtime_status: "nonexempt",
        timekeeping_mode: "manual",
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: org_admin,
        confirmed_at: Time.current
      )
    end

    TenantScope.with_company(other_demo_company.id) do
      ModuleSwitch.turn_on_for_demo!(other_demo_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: cross_org_admin, expected_id: nil)
    end
  end

  def staff_headers(user, target_company: company, extra: {})
    {
      "X-Company-Id" => target_company.id.to_s,
      "X-Organization-Id" => target_company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json"
    }.merge(bearer(user.clerk_id)).merge(extra)
  end

  def worker_headers(user, link, extra = {})
    bearer(user.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json").merge(extra)
  end

  def setup_groups_and_shifts!
    # 1. Operator sets up catalog + worker assignments + reviewer assignments
    post "/api/v1/admin/timekeeping_assignments/sites",
      params: { name: "North Yard", code: "NY" }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created)
    site_id = response.parsed_body.dig("site", "id")

    post "/api/v1/admin/timekeeping_assignments/work_categories",
      params: { name: "Field Service", code: "FS" }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created)
    category_id = response.parsed_body.dig("work_category", "id")

    post "/api/v1/admin/timekeeping_assignments/review_groups",
      params: { name: "North Review Group", code: "NORTH" }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created)
    north_group_id = response.parsed_body.dig("review_group", "id")

    post "/api/v1/admin/timekeeping_assignments/review_groups",
      params: { name: "South Review Group", code: "SOUTH" }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created)
    south_group_id = response.parsed_body.dig("review_group", "id")

    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: { review_group_id: north_group_id, site_ids: [ site_id ], primary_site_id: site_id, work_category_ids: [ category_id ] }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok)

    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_b.id}",
      params: { review_group_id: south_group_id, site_ids: [ site_id ], primary_site_id: site_id, work_category_ids: [ category_id ] }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok)

    post "/api/v1/admin/timekeeping_assignments/review_groups/#{north_group_id}/reviewers",
      params: { user_id: manager_north.id }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created)

    post "/api/v1/admin/timekeeping_assignments/review_groups/#{south_group_id}/reviewers",
      params: { user_id: manager_south.id }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created)

    # 2. Worker A clocks a 5.5h shift with a worker-reported meal waiver, and Worker B clocks a shift in South group
    shift_date = PayrollBusinessClock.today.iso8601
    shift_a_id = nil
    shift_b_id = nil
    travel_to Time.zone.parse("#{shift_date} 08:00:00 +10:00") do
      post "/api/v1/employee/clock/in",
        params: { action_key: "rev-a-in-1", site_id: site_id, work_category_id: category_id }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:created)
      shift_a_id = response.parsed_body.dig("shift", "id")

      post "/api/v1/employee/clock/in",
        params: { action_key: "rev-b-in-1", site_id: site_id, work_category_id: category_id }.to_json,
        headers: worker_headers(worker_b, link_b)
      expect(response).to have_http_status(:created)
      shift_b_id = response.parsed_body.dig("shift", "id")
    end

    travel_to Time.zone.parse("#{shift_date} 13:30:00 +10:00") do
      post "/api/v1/employee/clock/exceptions",
        params: {
          action_key: "rev-a-waiver-1",
          shift_id: shift_a_id,
          exception_type: "meal_waiver",
          work_date: shift_date,
          worker_consented: true,
          reason: "Short 5.5 hour day mutual meal waiver",
          evidence_summary: "Worker submitted waiver form"
        }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:created)

      post "/api/v1/employee/clock/out",
        params: { action_key: "rev-a-out-1" }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok)

      post "/api/v1/employee/clock/out",
        params: { action_key: "rev-b-out-1" }.to_json,
        headers: worker_headers(worker_b, link_b)
      expect(response).to have_http_status(:ok)
    end

    {
      site_id: site_id,
      category_id: category_id,
      north_group_id: north_group_id,
      south_group_id: south_group_id,
      shift_a_id: shift_a_id,
      shift_b_id: shift_b_id,
      shift_date: shift_date
    }
  end

  it "runs assignment-to-review, append-only corrections/decisions, OT distinction, replay, attestation, and stale conflict with zero mutation" do
    ctx = setup_groups_and_shifts!

    # Assigned reviewer (Manager North) sees ONLY Worker A's shift, not Worker B's
    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body["assigned_review_groups"].map { |g| g["id"] }).to eq([ ctx[:north_group_id] ])
    expect(body["shifts"].map { |s| s["id"] }).to eq([ ctx[:shift_a_id] ])

    shift_row = body["shifts"].first
    initial_token = shift_row.dig("source_revision", "revision_token")
    expect(shift_row["has_exceptions"]).to be(true)
    expect(shift_row.dig("original", "worked_seconds")).to eq(19_800)
    expect(shift_row.dig("compensable_time", "known_compensable_worked_seconds")).to eq(19_800)
    expect(shift_row.dig("pay_policy", "work_profile", "pay_basis")).to eq("hourly")
    expect(shift_row.dig("pay_policy", "work_profile", "overtime_status")).to eq("nonexempt")
    expect(shift_row.dig("source_revision", "correction_revision")).to eq(0)
    expect(shift_row.dig("source_revision", "decision_number")).to eq(0)
    expect(initial_token).to be_present

    # Record decision #1 with OT denied_unauthorized: known compensable time stays intact!
    decision_payload = {
      action_key: "decide-a-1",
      review_status: "approved",
      overtime_authorization_status: "denied_unauthorized",
      reason: "Worked time verified; overtime was not pre-authorized.",
      expected_correction_revision: 0,
      expected_decision_number: 0,
      expected_revision_token: initial_token
    }
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: decision_payload.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    dec1 = response.parsed_body
    after_dec1_token = dec1.dig("shift", "source_revision", "revision_token")
    expect(dec1.dig("decision", "decision_number")).to eq(1)
    expect(dec1.dig("decision", "review_status")).to eq("approved")
    expect(dec1.dig("decision", "overtime_authorization_status")).to eq("denied_unauthorized")
    expect(dec1.dig("decision", "compensable_worked_seconds")).to eq(19_800)
    expect(dec1.dig("shift", "compensable_time", "known_compensable_worked_seconds")).to eq(19_800)
    expect(dec1.dig("shift", "compensable_time", "compensable_regardless_of_ot_authorization")).to be(true)

    # Idempotent replay with identical action_key + payload returns 200 + X-Idempotent-Replay: true
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: decision_payload.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    expect(response.headers["X-Idempotent-Replay"]).to eq("true")
    expect(response.parsed_body.dig("decision", "id")).to eq(dec1.dig("decision", "id"))

    # Reusing same action_key with different payload returns 409 action_key_conflict
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: decision_payload.merge(reason: "Different reason").to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("action_key_conflict")

    # Stale concurrent decision (expected_decision_number: 0 when actual is 1) -> 409 stale_review_revision, ZERO mutation!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: {
        action_key: "decide-a-stale",
        review_status: "denied",
        overtime_authorization_status: "denied_unauthorized",
        reason: "Stale edit should not overwrite decision 1",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: initial_token
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("stale_review_revision")
    expect(response.parsed_body["current_decision_number"]).to eq(1)
    TenantScope.with_company(company.id) do
      expect(TimekeepingShiftReviewDecision.where(shift_id: ctx[:shift_a_id]).count).to eq(1)
    end

    # Append-only correction preserves original shift & punches untouched in DB!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
      params: {
        action_key: "correct-a-1",
        corrected_clocked_in_at: "#{ctx[:shift_date]}T08:00:00+10:00",
        corrected_clocked_out_at: "#{ctx[:shift_date]}T14:00:00+10:00",
        corrected_paid_break_seconds: 600,
        corrected_unpaid_break_seconds: 0,
        reason: "Worker stayed 30 min after phone battery died before clock-out.",
        expected_correction_revision: 0,
        expected_decision_number: 1,
        expected_revision_token: after_dec1_token
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    corr1 = response.parsed_body
    after_corr1_token = corr1.dig("shift", "source_revision", "revision_token")
    expect(corr1.dig("correction", "revision_number")).to eq(1)
    expect(corr1.dig("correction", "corrected_worked_seconds")).to eq(21_600)
    expect(corr1.dig("shift", "original", "worked_seconds")).to eq(19_800)
    expect(corr1.dig("shift", "effective", "worked_seconds")).to eq(21_600)
    expect(corr1.dig("shift", "source_revision", "correction_revision")).to eq(1)
    expect(corr1.dig("shift", "source_revision", "decision_covers_latest_correction")).to be(false)

    TenantScope.with_company(company.id) do
      shift_record = TimekeepingShift.find(ctx[:shift_a_id])
      expect(shift_record.worked_seconds).to eq(19_800)
      expect(shift_record.punches.count).to eq(2)
    end

    # Second decision targeting correction revision 1 preserves decision #1 in history
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: {
        action_key: "decide-a-2",
        review_status: "approved",
        overtime_authorization_status: "approved",
        reason: "Approved corrected 6.00 hour shift.",
        expected_correction_revision: 1,
        expected_decision_number: 1,
        expected_revision_token: after_corr1_token
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    dec2 = response.parsed_body
    expect(dec2.dig("decision", "decision_number")).to eq(2)
    expect(dec2.dig("decision", "target_source_revision")).to eq(1)
    expect(dec2.dig("decision", "compensable_worked_seconds")).to eq(21_600)
    expect(dec2.dig("shift", "decisions").map { |d| d["decision_number"] }).to eq([ 1, 2 ])
    expect(dec2.dig("shift", "source_revision", "decision_covers_latest_correction")).to be(true)

    # Employer attestation through review-scoped endpoint succeeds for assigned reviewer
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "attest-a-1",
        exception_type: "meal_waiver",
        work_date: ctx[:shift_date],
        reason: "Employer confirms mutual meal waiver for 6h shift.",
        evidence_summary: "Signed mutual meal waiver on file."
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
  end

  it "enforces same-company scope denial, cross-company denial, role boundaries, revocation, and self-review prohibition" do
    ctx = setup_groups_and_shifts!

    # Same-company org_admin WITHOUT review-group assignment is denied (company grant alone is NOT enough)
    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(org_admin)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("reviewer_scope_required")

    # Same-company unassigned manager is denied
    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}", headers: staff_headers(unassigned_manager)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("reviewer_scope_required")

    # Same-company Manager South (assigned ONLY to South) is denied reading, deciding, correcting, or attesting North shift A
    get "/api/v1/admin/timekeeping_reviews?review_group_id=#{ctx[:north_group_id]}", headers: staff_headers(manager_south)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}", headers: staff_headers(manager_south)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: {
        action_key: "south-unauth-dec",
        review_status: "approved",
        reason: "Should fail",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: "placeholder-token"
      }.to_json,
      headers: staff_headers(manager_south)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
      params: {
        action_key: "south-unauth-corr",
        corrected_clocked_in_at: "#{ctx[:shift_date]}T08:00:00+10:00",
        corrected_clocked_out_at: "#{ctx[:shift_date]}T14:00:00+10:00",
        reason: "Should fail",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: "placeholder-token"
      }.to_json,
      headers: staff_headers(manager_south)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "south-unauth-attest",
        exception_type: "meal_waiver",
        work_date: "2026-12-05",
        reason: "Should fail",
        evidence_summary: "Should fail"
      }.to_json,
      headers: staff_headers(manager_south)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

    # Plain accountant without client_management and client manager are denied without widening rights
    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(plain_accountant)
    expect(response).to have_http_status(:forbidden)

    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(client_manager)
    expect(response.status).to be_in([ 401, 403 ])

    # Cross-company admin is denied with Company A headers, and cannot probe shift A using Company B headers
    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(cross_org_admin, target_company: company)
    expect(response).to have_http_status(:forbidden)

    # Even if another org reviewer has a review group in other_demo_company, probing shift_a_id returns 404 (no cross-tenant leakage)
    cross_org_reviewer = create(
      :user,
      role: :manager,
      organization: other_organization,
      company: other_demo_company,
      explicit_company_assignments: true,
      name: "Cross Org Reviewer",
      clerk_id: "user_rev_cross_org_reviewer"
    )
    CompanyAssignment.create!(user: cross_org_reviewer, company: other_demo_company, granted_by: cross_org_admin)

    post "/api/v1/admin/timekeeping_assignments/review_groups",
      params: { name: "Other Org Group" }.to_json,
      headers: staff_headers(cross_org_admin, target_company: other_demo_company)
    other_group_id = response.parsed_body.dig("review_group", "id")

    # Self-grant is denied even for an org_admin
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{other_group_id}/reviewers",
      params: { user_id: cross_org_admin.id }.to_json,
      headers: staff_headers(cross_org_admin, target_company: other_demo_company)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("self_reviewer_grant_forbidden")

    post "/api/v1/admin/timekeeping_assignments/review_groups/#{other_group_id}/reviewers",
      params: { user_id: cross_org_reviewer.id }.to_json,
      headers: staff_headers(cross_org_admin, target_company: other_demo_company)
    expect(response).to have_http_status(:created)

    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}",
      headers: staff_headers(cross_org_reviewer, target_company: other_demo_company)
    expect(response).to have_http_status(:not_found)

    # Worker self-review limit: link manager_north to employee_a's employee record (dual-role manager) -> self-review blocked!
    TenantScope.with_company(company.id) do
      link_a.update!(status: "revoked", revoked_at: Time.current, revoked_by: org_admin)
      EmployeeAccountLink.create!(user: manager_north, company: company, employee: employee_a, status: "active")
    end

    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("shift", "self_review_blocked")).to be(true)

    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: {
        action_key: "self-review-attempt",
        review_status: "approved",
        reason: "Approving my own shift",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: "placeholder-token"
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("self_review_forbidden")

    # Revoking reviewer assignment immediately blocks subsequent reads
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{ctx[:north_group_id]}/reviewers/#{manager_north.id}/revoke",
      params: {}.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok)

    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("reviewer_scope_required")
  end

  it "returns 404 when timekeeping.phone_clock is switched off" do
    real_company = create(:company, organization: organization, name: "Real Off Co", payroll_environment: "live", demo: false)
    CompanyAssignment.create!(user: manager_north, company: real_company, granted_by: org_admin)

    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager_north, target_company: real_company)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body["code"]).to eq("module_switched_off")
  end

  it "restricts reviewer grant administration to org admins, denies self-grants, and fences #910 employer attestation and split pairs by review scope" do
    ctx = setup_groups_and_shifts!
    delegated_accountant = create(
      :user,
      role: :accountant,
      organization: organization,
      company: home_company,
      explicit_company_assignments: true,
      name: "Dan Delegated",
      clerk_id: "user_rev_delegated_acct"
    )
    CompanyAssignment.create!(user: delegated_accountant, company: company, granted_by: org_admin, client_management: true)

    # Manager and delegated accountant CANNOT assign themselves or revoke another reviewer
    [ manager_north, delegated_accountant ].each do |non_admin|
      post "/api/v1/admin/timekeeping_assignments/review_groups/#{ctx[:south_group_id]}/reviewers",
        params: { user_id: non_admin.id }.to_json,
        headers: staff_headers(non_admin)
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/timekeeping_assignments/review_groups/#{ctx[:south_group_id]}/reviewers/#{manager_south.id}/revoke",
        params: {}.to_json,
        headers: staff_headers(non_admin)
      expect(response).to have_http_status(:forbidden)
    end

    # Org admin CANNOT self-grant either
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{ctx[:north_group_id]}/reviewers",
      params: { user_id: org_admin.id }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("self_reviewer_grant_forbidden")

    # Existing #910 employer attestation endpoint honors the exact same review-group scope
    post "/api/v1/admin/timekeeping/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "legacy-cross-group-attest",
        exception_type: "meal_waiver",
        work_date: ctx[:shift_date],
        reason: "Cross-group attempt",
        evidence_summary: "Should be denied"
      }.to_json,
      headers: staff_headers(manager_south)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("review_group_unauthorized")
    expect(response.parsed_body).not_to have_key("shift")

    # Org admin without North review-group assignment is also denied on #910 endpoint for a North-routed shift
    post "/api/v1/admin/timekeeping/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "legacy-org-admin-unscoped-attest",
        exception_type: "meal_waiver",
        work_date: ctx[:shift_date],
        reason: "Unscoped org admin attempt",
        evidence_summary: "Should be denied"
      }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("reviewer_scope_required")

    # Split-shift pair spanning North (shift_a) and South (shift_a_evening) -> Manager North denied before write!
    put "/api/v1/admin/timekeeping_assignments/workers/#{employee_a.id}",
      params: { review_group_id: ctx[:south_group_id], site_ids: [ ctx[:site_id] ], primary_site_id: ctx[:site_id], work_category_ids: [ ctx[:category_id] ] }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok)

    shift_a_south_id = nil
    travel_to Time.zone.parse("#{ctx[:shift_date]} 21:00:00 +10:00") do
      post "/api/v1/employee/clock/in",
        params: { action_key: "rev-a-south-in", site_id: ctx[:site_id], work_category_id: ctx[:category_id] }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:created)
      shift_a_south_id = response.parsed_body.dig("shift", "id")
    end
    travel_to Time.zone.parse("#{ctx[:shift_date]} 23:00:00 +10:00") do
      post "/api/v1/employee/clock/out",
        params: { action_key: "rev-a-south-out" }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok)
    end

    # Manager North cannot attest split-shift emergency spanning into South (explicit or omitted related_shift_id)
    [
      "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      "/api/v1/admin/timekeeping/shifts/#{ctx[:shift_a_id]}/exceptions/attest"
    ].each_with_index do |path, idx|
      post path,
        params: {
          action_key: "split-cross-group-deny-#{idx}",
          exception_type: "split_shift_emergency",
          related_shift_id: shift_a_south_id,
          reason: "Cross-group split attempt",
          evidence_summary: "Ref"
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("review_group_unauthorized")
      expect(response.body).not_to include(shift_a_south_id.to_s)
    end

    # Omitting related_shift_id also denies without disclosing inaccessible paired shift ID
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "split-cross-group-auto-deny",
        exception_type: "split_shift_emergency",
        reason: "Auto-pair cross-group attempt",
        evidence_summary: "Ref"
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("review_group_unauthorized")
    expect(response.body).not_to include(shift_a_south_id.to_s)

    # Correcting North shift A to overlap South shift does NOT disclose South shift ID
    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    shift_a_token = response.parsed_body.dig("shift", "source_revision", "revision_token")

    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
      params: {
        action_key: "overlap-cross-group-corr",
        corrected_clocked_in_at: "#{ctx[:shift_date]}T08:00:00+10:00",
        corrected_clocked_out_at: "#{ctx[:shift_date]}T22:00:00+10:00",
        reason: "Overlap test",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: shift_a_token
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("overlapping_shift")
    expect(response.parsed_body).not_to have_key("conflicting_shift_id")
  end

  it "filters authorization and facets before pagination, routes by historical assignment without work choice, and excludes unassigned shifts" do
    ctx = setup_groups_and_shifts!

    post "/api/v1/admin/timekeeping_assignments/review_groups",
      params: { name: "East High-Volume Group", code: "EAST" }.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created)
    east_group_id = response.parsed_body.dig("review_group", "id")

    employee_c = create(:employee, company: company, department: nil, first_name: "Cara", last_name: "Diaz", employment_type: "hourly")

    unassigned_shift_id = nil
    prior_north_shift_id = nil
    newer_south_shift_id = nil

    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject_c = TimekeepingClockSubject.create!(company: company, employee: employee_c, subject_kind: "employee")
      east_subject = TimekeepingClockSubject.create!(company: company, employee: create(:employee, company: company, department: nil, first_name: "Eli", last_name: "East"), subject_kind: "employee")

      t0 = Time.zone.parse("2026-11-10 08:00:00 +10:00").utc
      # Unassigned shift BEFORE any worker assignment existed
      unassigned_shift = TimekeepingShift.create!(
        company: company, clock_subject: subject_c, module_switch: activation,
        status: "completed", entry_source: "manual_recovery",
        clocked_in_at: t0 - 2.days, clocked_out_at: t0 - 2.days + 4.hours,
        clock_in_work_date: Date.new(2026, 11, 8), clock_out_work_date: Date.new(2026, 11, 8),
        workweek_started_on: Date.new(2026, 11, 8), timezone: "Pacific/Guam", worked_seconds: 14_400
      )
      unassigned_shift_id = unassigned_shift.id.to_s

      # Historical Assignment v1: North [t0, t0 + 5 days)
      TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: subject_c, employee: employee_c,
        review_group_id: ctx[:north_group_id], version: 1, status: "superseded",
        assigned_by_user: org_admin, assigned_at: t0,
        superseded_at: t0 + 5.days, superseded_by_user: org_admin
      )
      # Historical shift WITHOUT work_choice_record during v1 (North)
      prior_north_shift = TimekeepingShift.create!(
        company: company, clock_subject: subject_c, module_switch: activation,
        status: "completed", entry_source: "manual_recovery",
        clocked_in_at: t0 + 1.day, clocked_out_at: t0 + 1.day + 6.hours,
        clock_in_work_date: Date.new(2026, 11, 11), clock_out_work_date: Date.new(2026, 11, 11),
        workweek_started_on: Date.new(2026, 11, 8), timezone: "Pacific/Guam", worked_seconds: 21_600
      )
      prior_north_shift_id = prior_north_shift.id.to_s

      # Current Assignment v2: South [t0 + 5 days, nil)
      TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: subject_c, employee: employee_c,
        review_group_id: ctx[:south_group_id], version: 2, status: "active",
        assigned_by_user: org_admin, assigned_at: t0 + 5.days
      )
      # Newer shift WITHOUT work_choice_record during v2 (South)
      newer_south_shift = TimekeepingShift.create!(
        company: company, clock_subject: subject_c, module_switch: activation,
        status: "completed", entry_source: "manual_recovery",
        clocked_in_at: t0 + 6.days, clocked_out_at: t0 + 6.days + 6.hours,
        clock_in_work_date: Date.new(2026, 11, 16), clock_out_work_date: Date.new(2026, 11, 16),
        workweek_started_on: Date.new(2026, 11, 15), timezone: "Pacific/Guam", worked_seconds: 21_600
      )
      newer_south_shift_id = newer_south_shift.id.to_s

      # Seed 105 newer unrelated shifts in East group (exceeding SHIFTS_LIMIT = 100)
      east_start = Time.zone.parse("2026-11-20 08:00:00 +10:00").utc
      TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: east_subject, employee: east_subject.employee,
        review_group_id: east_group_id, version: 1, status: "active",
        assigned_by_user: org_admin, assigned_at: east_start - 1.day
      )
      105.times do |i|
        s_in = east_start + (i * 3).hours
        s_out = s_in + 2.hours
        d = PayrollBusinessClock.date_for(s_in)
        TimekeepingShift.create!(
          company: company, clock_subject: east_subject, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: s_in, clocked_out_at: s_out,
          clock_in_work_date: d, clock_out_work_date: PayrollBusinessClock.date_for(s_out),
          workweek_started_on: d - d.wday.days, timezone: "Pacific/Guam", worked_seconds: 7200
        )
      end
    end

    # Manager North sees historical North shift (NOT pushed out by 105 East shifts, NOT reassigned to South!)
    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    north_ids = response.parsed_body["shifts"].map { |s| s["id"] }
    expect(north_ids).to include(prior_north_shift_id)
    expect(north_ids).not_to include(newer_south_shift_id, unassigned_shift_id)

    # Manager South sees newer South shift (NOT pushed out by 105 East shifts, NOT seeing historical North shift!)
    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager_south)
    expect(response).to have_http_status(:ok)
    south_ids = response.parsed_body["shifts"].map { |s| s["id"] }
    expect(south_ids).to include(newer_south_shift_id)
    expect(south_ids).not_to include(prior_north_shift_id, unassigned_shift_id)

    # Unassigned shift is explicitly denied on detail view for group-scoped reviewers
    get "/api/v1/admin/timekeeping_reviews/shifts/#{unassigned_shift_id}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("review_group_unauthorized")
  end

  it "invalidates stale approvals after correction or attestation, blocks open-shift approval, respects Guam workweek boundaries, confirmed exempt profiles, and stable retry fingerprints" do
    ctx = setup_groups_and_shifts!

    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    token_0 = response.parsed_body.dig("shift", "source_revision", "revision_token")

    # 1. Approve shift A (rev 0), then correct it -> status reverts to pending in filters & summary while retaining decision #1
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: {
        action_key: "stale-test-dec-1",
        review_status: "approved",
        reason: "Initial approval of 5.5h shift",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: token_0
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    token_1 = response.parsed_body.dig("shift", "source_revision", "revision_token")

    # Correction expands shift A from 5.5h to 7.0h (>6h meal waiver cap!)
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
      params: {
        action_key: "stale-test-corr-1",
        corrected_clocked_in_at: "#{ctx[:shift_date]}T08:00:00+10:00",
        corrected_clocked_out_at: "#{ctx[:shift_date]}T15:00:00+10:00",
        reason: "Worker worked 7h total",
        expected_correction_revision: 0,
        expected_decision_number: 1,
        expected_revision_token: token_1
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    token_2 = response.parsed_body.dig("shift", "source_revision", "revision_token")
    expect(response.parsed_body.dig("shift", "current_review_status")).to eq("pending")
    expect(response.parsed_body.dig("shift", "current_decision")).to be_nil
    expect(response.parsed_body.dig("shift", "decisions").length).to eq(1)
    expect(response.parsed_body.dig("shift", "source_revision", "decision_covers_current_material")).to be(false)

    # Pending filter includes invalidated shift; approved filter excludes it
    get "/api/v1/admin/timekeeping_reviews?status=pending", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["shifts"].map { |s| s["id"] }).to include(ctx[:shift_a_id])
    expect(response.parsed_body.dig("summary", "pending_count")).to eq(1)
    expect(response.parsed_body.dig("summary", "approved_count")).to eq(0)

    get "/api/v1/admin/timekeeping_reviews?status=approved", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["shifts"].map { |s| s["id"] }).not_to include(ctx[:shift_a_id])

    # Attestation uses corrected 7.0h interval -> meal waiver rejected as >6h!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "attest-after-7h-corr",
        exception_type: "meal_waiver",
        work_date: ctx[:shift_date],
        reason: "Trying waiver on corrected 7h shift",
        evidence_summary: "Should fail because corrected shift is 7h"
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("meal_waiver_ineligible_duration")

    # Correct back to 5.5h with different break seconds, then test stable retry of stale-test-corr-1 (which omitted breaks!)
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
      params: {
        action_key: "stale-test-corr-2",
        corrected_clocked_in_at: "#{ctx[:shift_date]}T08:00:00+10:00",
        corrected_clocked_out_at: "#{ctx[:shift_date]}T13:30:00+10:00",
        corrected_paid_break_seconds: 900,
        corrected_unpaid_break_seconds: 0,
        reason: "Back to 5.5h with 15m paid break",
        expected_correction_revision: 1,
        expected_decision_number: 1,
        expected_revision_token: token_2
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    token_3 = response.parsed_body.dig("shift", "source_revision", "revision_token")

    # Identical retry of stale-test-corr-1 (omitted breaks) STILL replays prior rev 1 even after rev 2 changed breaks!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
      params: {
        action_key: "stale-test-corr-1",
        corrected_clocked_in_at: "#{ctx[:shift_date]}T08:00:00+10:00",
        corrected_clocked_out_at: "#{ctx[:shift_date]}T15:00:00+10:00",
        reason: "Worker worked 7h total",
        expected_correction_revision: 0,
        expected_decision_number: 1,
        expected_revision_token: token_1
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    expect(response.headers["X-Idempotent-Replay"]).to eq("true")
    expect(response.parsed_body.dig("correction", "revision_number")).to eq(1)

    # Approve rev 2, then record employer attestation -> approval becomes stale/pending!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: {
        action_key: "stale-test-dec-2",
        review_status: "approved",
        reason: "Approved rev 2 before attestation",
        expected_correction_revision: 2,
        expected_decision_number: 1,
        expected_revision_token: token_3
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig("shift", "current_review_status")).to eq("approved")

    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "attest-invalidates-dec-2",
        exception_type: "meal_waiver",
        work_date: ctx[:shift_date],
        reason: "Attesting meal waiver on 5.5h shift",
        evidence_summary: "Signed waiver"
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)

    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("shift", "current_review_status")).to eq("pending")
    expect(response.parsed_body.dig("shift", "source_revision", "decision_covers_current_material")).to be(false)

    # 2. Open shift cannot be approved as final
    open_shift_id = nil
    travel_to Time.zone.parse("#{ctx[:shift_date]} 18:00:00 +10:00") do
      post "/api/v1/employee/clock/in",
        params: { action_key: "open-shift-in-1", site_id: ctx[:site_id], work_category_id: ctx[:category_id] }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:created)
      open_shift_id = response.parsed_body.dig("shift", "id")
    end

    get "/api/v1/admin/timekeeping_reviews/shifts/#{open_shift_id}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    open_shift_token = response.parsed_body.dig("shift", "source_revision", "revision_token")

    post "/api/v1/admin/timekeeping_reviews/shifts/#{open_shift_id}/decisions",
      params: {
        action_key: "open-shift-approve-blocked",
        review_status: "approved",
        reason: "Cannot approve open shift",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: open_shift_token
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("shift_not_completed")

    # 3. Guam workweek boundary overnight split + confirmed vs unconfirmed exempt profile
    salaried_emp = create(:employee, company: company, department: nil, first_name: "Sal", last_name: "Exempt", employment_type: "salary")
    overnight_shift_id = nil
    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      sal_subject = TimekeepingClockSubject.create!(company: company, employee: salaried_emp, subject_kind: "employee")
      # Unconfirmed exempt profile MUST NOT suppress OT!
      profile = EmployeeWorkProfile.create!(
        company: company,
        employee: salaried_emp,
        effective_on: Date.new(2026, 1, 1),
        pay_basis: "salary",
        overtime_status: "exempt",
        timekeeping_mode: "manual",
        standard_weekly_hours: 40,
        exemption_reason: "Executive duties pending confirmation",
        source: "imported",
        confirmation_status: "needs_confirmation"
      )
      TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: sal_subject, employee: salaried_emp,
        review_group_id: ctx[:north_group_id], version: 1, status: "active",
        assigned_by_user: org_admin, assigned_at: Time.zone.parse("2026-11-01 00:00:00 +10:00").utc
      )
      # Week starting Sun 2026-11-29: 39h Mon-Thu (3 x 13h)
      [ Date.new(2026, 11, 30), Date.new(2026, 12, 1), Date.new(2026, 12, 2) ].each do |d|
        TimekeepingShift.create!(
          company: company, clock_subject: sal_subject, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: Time.zone.parse("#{d.iso8601} 07:00:00 +10:00").utc,
          clocked_out_at: Time.zone.parse("#{d.iso8601} 20:00:00 +10:00").utc,
          clock_in_work_date: d, clock_out_work_date: d,
          workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam", worked_seconds: 46_800
        )
      end
      # Overnight shift Sat 2026-12-05 22:00 -> Sun 2026-12-06 06:00 ChST (2h in Week 1 -> 41h = 1h OT; 6h in Week 2 -> 0h OT)
      overnight = TimekeepingShift.create!(
        company: company, clock_subject: sal_subject, module_switch: activation,
        status: "completed", entry_source: "manual_recovery",
        clocked_in_at: Time.zone.parse("2026-12-05 22:00:00 +10:00").utc,
        clocked_out_at: Time.zone.parse("2026-12-06 06:00:00 +10:00").utc,
        clock_in_work_date: Date.new(2026, 12, 5), clock_out_work_date: Date.new(2026, 12, 6),
        workweek_started_on: Date.new(2026, 11, 29), timezone: "Pacific/Guam", worked_seconds: 28_800
      )
      overnight_shift_id = overnight.id.to_s
      @sal_profile_id = profile.id
    end

    get "/api/v1/admin/timekeeping_reviews/shifts/#{overnight_shift_id}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    comp = response.parsed_body.dig("shift", "compensable_time")
    # Unconfirmed exempt does NOT suppress OT; Guam workweek split allocates 2h to Week 1 (41h total, 1h OT) and 6h to Week 2!
    expect(comp["overtime_flagged"]).to be(true)
    expect(comp["weekly_worked_seconds"]).to eq(41 * 3600)
    expect(comp["weekly_overtime_seconds"]).to eq(1 * 3600)
    expect(comp.dig("workweek_breakdown", "2026-11-29", "worked_seconds")).to eq(41 * 3600)
    expect(comp.dig("workweek_breakdown", "2026-12-06", "worked_seconds")).to eq(6 * 3600)

    # Confirming the exempt profile now suppresses OT evidence
    TenantScope.with_company(company.id) do
      EmployeeWorkProfile.find(@sal_profile_id).update!(
        confirmation_status: "confirmed",
        confirmed_by: org_admin,
        confirmed_at: Time.current
      )
    end

    get "/api/v1/admin/timekeeping_reviews/shifts/#{overnight_shift_id}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("shift", "compensable_time", "overtime_flagged")).to be(false)
    expect(response.parsed_body.dig("shift", "compensable_time", "weekly_overtime_seconds")).to eq(0)

    # 4. Identical retry of stale-test-dec-1 (omitted OT status) still succeeds, and revoking reviewer denies retry!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: {
        action_key: "stale-test-dec-1",
        review_status: "approved",
        reason: "Initial approval of 5.5h shift",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: token_0
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    expect(response.headers["X-Idempotent-Replay"]).to eq("true")

    post "/api/v1/admin/timekeeping_assignments/review_groups/#{ctx[:north_group_id]}/reviewers/#{manager_north.id}/revoke",
      params: {}.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok)

    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: {
        action_key: "stale-test-dec-1",
        review_status: "approved",
        reason: "Initial approval of 5.5h shift",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: token_0
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:forbidden)
  end

  it "isolates out-of-group policy totals, decision metadata, attestation errors, and replays while preserving true internal outcomes and symmetric pair visibility" do
    ctx = setup_groups_and_shifts!
    dual_manager = create(
      :user,
      role: :manager,
      organization: organization,
      company: home_company,
      explicit_company_assignments: true,
      name: "Dana Dual",
      clerk_id: "user_rev_dual_mgr"
    )
    CompanyAssignment.create!(user: dual_manager, company: company, granted_by: org_admin)

    # Grant dual_manager BOTH North and South
    [ ctx[:north_group_id], ctx[:south_group_id] ].each do |gid|
      post "/api/v1/admin/timekeeping_assignments/review_groups/#{gid}/reviewers",
        params: { user_id: dual_manager.id }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created)
    end

    # Seed an isolated worker with shifts in BOTH North (accessible to manager_north) and South (inaccessible to manager_north)
    cross_emp = create(:employee, company: company, department: nil, first_name: "Maya", last_name: "Cross", employment_type: "hourly")
    north_shift_id = nil
    south_same_day_shift_id = nil
    north_split_b_id = nil
    south_week_shift_ids = []

    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject = TimekeepingClockSubject.create!(company: company, employee: cross_emp, subject_kind: "employee")
      EmployeeWorkProfile.create!(
        company: company, employee: cross_emp, effective_on: Date.new(2026, 1, 1),
        pay_basis: "hourly", overtime_status: "nonexempt", timekeeping_mode: "manual",
        standard_weekly_hours: 40, source: "imported", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current
      )
      site = TimekeepingSite.find(ctx[:site_id])
      cat = TimekeepingWorkCategory.find(ctx[:category_id])
      assignment = TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: subject, employee: cross_emp,
        review_group_id: ctx[:north_group_id], version: 1, status: "active",
        assigned_by_user: org_admin, assigned_at: Time.zone.parse("2026-11-28 00:00:00 +10:00").utc
      )
      TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: site)
      TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: cat)
      cross_worker = create(:user, role: :portal_employee, organization: organization, company: company, name: "Maya Cross", email: "maya.cross@demo-clock.example", clerk_id: "user_rev_maya_cross")
      cross_link = EmployeeAccountLink.create!(user: cross_worker, company: company, employee: cross_emp, status: "active")

      make_shift = lambda do |in_str, out_str, group_id, key_suffix|
        s_in = Time.zone.parse(in_str).utc
        s_out = Time.zone.parse(out_str).utc
        d_in = PayrollBusinessClock.date_for(s_in)
        d_out = PayrollBusinessClock.date_for(s_out)
        s = TimekeepingShift.create!(
          company: company, clock_subject: subject, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: s_in, clocked_out_at: s_out,
          clock_in_work_date: d_in, clock_out_work_date: d_out,
          workweek_started_on: d_in - d_in.wday.days, timezone: "Pacific/Guam",
          worked_seconds: TimekeepingShift.rounded_interval_seconds(s_in, s_out)
        )
        opening_punch = TimekeepingPunch.create!(
          company: company, clock_subject: subject, employee: cross_emp, shift: s,
          module_switch: activation, actor_user: cross_worker, employee_account_link: cross_link,
          punch_type: "clock_in", capture_channel: "phone", occurred_at: s_in,
          work_date: d_in, workweek_started_on: d_in - d_in.wday.days, timezone: "Pacific/Guam",
          client_action_key: "wcr-iso-#{key_suffix}"
        )
        TimekeepingWorkChoiceRecord.create!(
          company: company, clock_subject: subject, employee: cross_emp, shift: s,
          punch: opening_punch, punch_type: "clock_in",
          module_switch: activation, worker_assignment: assignment, assignment_version: assignment.version,
          site: site, work_category: cat, review_group_id: group_id,
          capture_channel: "phone", actor_user: cross_worker, employee_account_link: cross_link,
          site_name_snapshot: site.name, work_category_name_snapshot: cat.name,
          recorded_at: s_in, work_date: d_in,
          timezone: "Pacific/Guam", client_action_key: opening_punch.client_action_key
        )
        s
      end

      # Dec 5: 4h in North (08:00-12:00) + 3h in South (13:00-16:00) -> 7h total (>6h, meal waiver INELIGIBLE!)
      north_shift = make_shift.call("2026-12-05 08:00:00 +10:00", "2026-12-05 12:00:00 +10:00", ctx[:north_group_id], "n1")
      north_shift_id = north_shift.id.to_s
      south_same_day = make_shift.call("2026-12-05 13:00:00 +10:00", "2026-12-05 16:00:00 +10:00", ctx[:south_group_id], "s1")
      south_same_day_shift_id = south_same_day.id.to_s

      # Dec 1-4 in South: 35h total -> combined with Dec 5 (4h North + 3h South) = 42h (>40h OT!)
      [
        [ "2026-12-01 08:00:00 +10:00", "2026-12-01 18:00:00 +10:00", "sw1" ],
        [ "2026-12-02 08:00:00 +10:00", "2026-12-02 18:00:00 +10:00", "sw2" ],
        [ "2026-12-03 08:00:00 +10:00", "2026-12-03 18:00:00 +10:00", "sw3" ],
        [ "2026-12-04 08:00:00 +10:00", "2026-12-04 13:00:00 +10:00", "sw4" ]
      ].each do |i_s, o_s, suf|
        south_week_shift_ids << make_shift.call(i_s, o_s, ctx[:south_group_id], suf).id.to_s
      end

      # Dec 5 22:30-23:30 in North: forms >14h split-shift pair with north_shift (08:00-23:30 = 15.5h)
      north_split_b = make_shift.call("2026-12-05 22:30:00 +10:00", "2026-12-05 23:30:00 +10:00", ctx[:north_group_id], "n2")
      north_split_b_id = north_split_b.id.to_s
    end

    # 1. Manager North reads north_shift: true internal policy outcomes preserved, out-of-group totals NEVER leaked!
    get "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    detail = response.parsed_body["shift"]
    # True internal workday is 4h (North) + 3h (South) + 1h (North split B) = 8h > 6h -> meal_waiver_eligible MUST be false!
    expect(detail.dig("policy_summary", "meal_required")).to be(true)
    expect(detail.dig("policy_summary", "meal_waiver_eligible")).to be(false)
    expect(detail.dig("policy_summary", "visibility_scope")).to eq("review_group_scoped")
    expect(detail.dig("policy_summary", "includes_out_of_scope_shifts")).to be(true)
    # Visible workday_worked_seconds shows ONLY North's 5h (4h + 1h = 18_000s), NEVER South's 3h (28_800s)!
    expect(detail.dig("policy_summary", "workday_worked_seconds")).to eq(18_000)
    expect(detail.dig("policy_summary", "workday_worked_breakdown", "2026-12-05")).to eq(18_000)
    # True internal weekly OT is flagged (43h > 40h), while visible weekly_worked_seconds shows ONLY North's 5h (18_000s)!
    expect(detail.dig("compensable_time", "overtime_flagged")).to be(true)
    expect(detail.dig("compensable_time", "weekly_worked_seconds")).to eq(18_000)
    expect(detail.dig("compensable_time", "weekly_overtime_seconds")).to eq(0)
    expect(detail.dig("compensable_time", "weekly_totals_scope")).to eq("review_group_scoped")
    expect(detail.dig("compensable_time", "includes_out_of_scope_shifts")).to be(true)
    expect(response.body).not_to include(south_same_day_shift_id)

    # 2. Meal waiver attestation on north_shift is rejected (true internal workday > 6h), and error details do NOT leak South's 3h!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}/exceptions/attest",
      params: {
        action_key: "iso-meal-waiver-deny",
        exception_type: "meal_waiver",
        work_date: "2026-12-05",
        reason: "Attempt waiver",
        evidence_summary: "Ref"
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("meal_waiver_ineligible_duration")
    expect(response.parsed_body["workday_worked_seconds"]).to eq(18_000)
    expect(response.parsed_body["visibility_scope"]).to eq("review_group_scoped")

    # 3. Dual-group reviewer records decision (storing 43h weekly_worked_seconds in DB); single-group Manager North MUST NOT see 43h in decision.metadata!
    get "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}", headers: staff_headers(dual_manager)
    expect(response).to have_http_status(:ok)
    dual_token = response.parsed_body.dig("shift", "source_revision", "revision_token")
    expect(response.parsed_body.dig("shift", "compensable_time", "weekly_worked_seconds")).to eq(43 * 3600)

    post "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}/decisions",
      params: {
        action_key: "dual-dec-1",
        review_status: "approved",
        overtime_authorization_status: "approved",
        reason: "Dual manager approves",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: dual_token
      }.to_json,
      headers: staff_headers(dual_manager)
    expect(response).to have_http_status(:created)

    get "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    north_dec_meta = response.parsed_body.dig("shift", "decisions", 0, "metadata")
    expect(north_dec_meta).not_to have_key("weekly_worked_seconds")
    expect(north_dec_meta).not_to have_key("weekly_overtime_seconds")
    expect(north_dec_meta).not_to have_key("workweek_breakdown")
    expect(north_dec_meta["overtime_flagged"]).to be(true)

    # Even for dual_manager, historical decision metadata omits multi-shift weekly aggregates (live totals live in compensable_time),
    # while the raw append-only DB row retains the internal audit values.
    get "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}", headers: staff_headers(dual_manager)
    expect(response).to have_http_status(:ok)
    dual_dec_meta = response.parsed_body.dig("shift", "decisions", 0, "metadata")
    expect(dual_dec_meta).not_to have_key("weekly_worked_seconds")
    expect(dual_dec_meta).not_to have_key("weekly_overtime_seconds")
    expect(dual_dec_meta["overtime_flagged"]).to be(true)
    TenantScope.with_company(company.id) do
      raw_dec = TimekeepingShiftReviewDecision.find_by!(company_id: company.id, action_key: "dual-dec-1")
      expect(raw_dec.metadata["weekly_worked_seconds"]).to eq(43 * 3600)
      expect(raw_dec.metadata["weekly_overtime_seconds"]).to eq(3 * 3600)
    end

    # 4. Symmetric visibility of split-shift exception anchored on north_shift (related: north_split_b) from BOTH sides!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}/exceptions/attest",
      params: {
        action_key: "sym-split-attest-1",
        exception_type: "split_shift_emergency",
        related_shift_id: north_split_b_id,
        reason: "Typhoon emergency coverage",
        evidence_summary: "Incident #914-SYM"
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    # Attestation response omits historical multi-shift aggregate fields (live scoped totals come from GET shift detail)
    expect(response.parsed_body.dig("shift", "policy_summary")).not_to have_key("workday_worked_seconds")
    expect(response.parsed_body.dig("shift", "policy_summary")).not_to have_key("workday_worked_breakdown")
    expect(response.parsed_body.dig("shift", "policy_summary")).not_to have_key("split_shift_span_seconds")
    expect(response.parsed_body.dig("shift", "policy_summary", "split_shift_emergency_effective")).to be(true)

    [ north_shift_id, north_split_b_id ].each do |side_id|
      get "/api/v1/admin/timekeeping_reviews/shifts/#{side_id}", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      exc_summaries = response.parsed_body.dig("shift", "exceptions").map { |e| e["evidence_summary"] }
      expect(exc_summaries).to include("Incident #914-SYM")
    end

    # 5. Replay after revoking paired shift's group fails closed (403) even for auto-resolved split-shift pair!
    # Create an isolated auto-resolved split pair across North (06:00-08:00 Dec 9) + South (21:00-22:00 Dec 9)
    dec9_north_id = nil
    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: cross_emp.id)
      site = TimekeepingSite.find(ctx[:site_id])
      cat = TimekeepingWorkCategory.find(ctx[:category_id])
      assignment = TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: subject.id).last!
      cross_link = EmployeeAccountLink.find_by!(company_id: company.id, employee_id: cross_emp.id)
      [
        [ "2026-12-09 06:00:00 +10:00", "2026-12-09 08:00:00 +10:00", ctx[:north_group_id], "d9n" ],
        [ "2026-12-09 21:00:00 +10:00", "2026-12-09 22:00:00 +10:00", ctx[:south_group_id], "d9s" ]
      ].each do |i_s, o_s, gid, suf|
        s_in = Time.zone.parse(i_s).utc
        s_out = Time.zone.parse(o_s).utc
        s = TimekeepingShift.create!(
          company: company, clock_subject: subject, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: s_in, clocked_out_at: s_out,
          clock_in_work_date: Date.new(2026, 12, 9), clock_out_work_date: Date.new(2026, 12, 9),
          workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
          worked_seconds: TimekeepingShift.rounded_interval_seconds(s_in, s_out)
        )
        opening_punch = TimekeepingPunch.create!(
          company: company, clock_subject: subject, employee: cross_emp, shift: s,
          module_switch: activation, actor_user: cross_link.user, employee_account_link: cross_link,
          punch_type: "clock_in", capture_channel: "phone", occurred_at: s_in,
          work_date: Date.new(2026, 12, 9), workweek_started_on: Date.new(2026, 12, 6),
          timezone: "Pacific/Guam", client_action_key: "wcr-d9-#{suf}"
        )
        TimekeepingWorkChoiceRecord.create!(
          company: company, clock_subject: subject, employee: cross_emp, shift: s,
          punch: opening_punch, punch_type: "clock_in",
          module_switch: activation, worker_assignment: assignment, assignment_version: assignment.version,
          site: site, work_category: cat, review_group_id: gid,
          capture_channel: "phone", actor_user: cross_link.user, employee_account_link: cross_link,
          site_name_snapshot: site.name, work_category_name_snapshot: cat.name,
          recorded_at: s_in, work_date: Date.new(2026, 12, 9),
          timezone: "Pacific/Guam", client_action_key: opening_punch.client_action_key
        )
        dec9_north_id = s.id.to_s if suf == "d9n"
      end
    end

    # Dual manager attests BOTH a meal_waiver (3h total on Dec 9) AND an auto-resolved split-shift emergency (omitting related_shift_id)
    meal_payload = {
      action_key: "dual-d9-meal-replay",
      exception_type: "meal_waiver",
      work_date: "2026-12-09",
      reason: "3h workday waiver",
      evidence_summary: "Waiver #D9"
    }
    post "/api/v1/admin/timekeeping_reviews/shifts/#{dec9_north_id}/exceptions/attest",
      params: meal_payload.to_json,
      headers: staff_headers(dual_manager)
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig("exception", "metadata")).not_to have_key("workday_worked_seconds_at_capture")
    expect(response.parsed_body.dig("exception", "metadata")).not_to have_key("workday_worked_breakdown")
    expect(response.parsed_body.dig("shift", "policy_summary")).not_to have_key("workday_worked_seconds")
    response.parsed_body.dig("shift", "exceptions").each do |nested_exc|
      expect(nested_exc["metadata"]).not_to have_key("workday_worked_seconds_at_capture")
      expect(nested_exc["metadata"]).not_to have_key("workday_worked_breakdown")
    end
    TenantScope.with_company(company.id) do
      raw_exc = TimekeepingShiftException.find_by!(company_id: company.id, shift_id: dec9_north_id, exception_type: "meal_waiver")
      expect(raw_exc.metadata["workday_worked_seconds_at_capture"]).to eq(10_800)
    end

    auto_split_payload = {
      action_key: "dual-d9-split-auto",
      exception_type: "split_shift_emergency",
      reason: "Auto-resolved split pair across North and South",
      evidence_summary: "Incident #D9-SPLIT"
    }
    post "/api/v1/admin/timekeeping_reviews/shifts/#{dec9_north_id}/exceptions/attest",
      params: auto_split_payload.to_json,
      headers: staff_headers(dual_manager)
    expect(response).to have_http_status(:created)

    # Revoke South from dual_manager (still holds North!)
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{ctx[:south_group_id]}/reviewers/#{dual_manager.id}/revoke",
      params: {}.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok)

    # Replaying auto-resolved split-shift attestation MUST fail closed (403) because paired South shift is now unauthorized!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{dec9_north_id}/exceptions/attest",
      params: auto_split_payload.to_json,
      headers: staff_headers(dual_manager)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

    # Move South shift out of Dec 9 onto Dec 10 via correction by South manager (so current Dec 9 has no inaccessible shift!)
    dec9_south_id = nil
    TenantScope.with_company(company.id) do
      subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: cross_emp.id)
      dec9_south = TimekeepingShift.where(company_id: company.id, clock_subject_id: subject.id, clock_in_work_date: Date.new(2026, 12, 9))
        .where.not(id: dec9_north_id).first!
      dec9_south_id = dec9_south.id.to_s
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      TimekeepingShiftCorrection.create!(
        company: company, clock_subject: subject, employee: cross_emp, shift: dec9_south,
        module_switch: activation, review_group_id: ctx[:south_group_id], actor_user: manager_south,
        revision_number: 1,
        corrected_clocked_in_at: Time.zone.parse("2026-12-10 10:00:00 +10:00").utc,
        corrected_clocked_out_at: Time.zone.parse("2026-12-10 11:00:00 +10:00").utc,
        corrected_clock_in_work_date: Date.new(2026, 12, 10),
        corrected_clock_out_work_date: Date.new(2026, 12, 10),
        corrected_workweek_started_on: Date.new(2026, 12, 6),
        timezone: "Pacific/Guam",
        corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, corrected_worked_seconds: 3600,
        reason: "South shift actually occurred on Dec 10",
        action_key: "move-d9-south-out", request_fingerprint: "c" * 64, recorded_at: Time.current
      )

      # Also verify legacy cached outcome_payload containing capture-time aggregates is sanitized on replay
      stored_action = TimekeepingClockAction.find_by!(company_id: company.id, action_key: "dual-d9-meal-replay")
      legacy_payload = stored_action.outcome_payload.deep_dup
      legacy_payload["exception"]["metadata"]["workday_worked_seconds_at_capture"] = 10_800
      legacy_payload["exception"]["metadata"]["workday_worked_breakdown"] = { "2026-12-09" => 10_800 }
      legacy_payload["shift"]["exceptions"].each do |row|
        row["metadata"]["workday_worked_seconds_at_capture"] = 10_800
        row["metadata"]["workday_worked_breakdown"] = { "2026-12-09" => 10_800 }
      end
      legacy_payload["shift"]["policy_summary"]["workday_worked_seconds"] = 10_800
      legacy_payload["shift"]["policy_summary"]["workday_worked_breakdown"] = { "2026-12-09" => 10_800 }
      sanitized_legacy = Timekeeping::ReviewVisibility.project_attestation_replay_payload(
        cached_payload: legacy_payload,
        accessible_shift_ids: Set[dec9_north_id.to_i]
      )
      expect(sanitized_legacy.dig("exception", "metadata")).not_to have_key("workday_worked_seconds_at_capture")
      expect(sanitized_legacy.dig("exception", "metadata")).not_to have_key("workday_worked_breakdown")
      expect(sanitized_legacy.dig("shift", "policy_summary")).not_to have_key("workday_worked_seconds")
      sanitized_legacy.dig("shift", "exceptions").each do |nested_exc|
        expect(nested_exc["metadata"]).not_to have_key("workday_worked_seconds_at_capture")
        expect(nested_exc["metadata"]).not_to have_key("workday_worked_breakdown")
      end
    end

    # Replay meal_waiver after South grant revoked AND South moved out of Dec 9:
    # MUST succeed (North anchor still authorized), NEVER leak 10_800 anywhere (top-level or nested),
    # and NEVER label today's clamped 7200 as workday_worked_seconds_at_capture!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{dec9_north_id}/exceptions/attest",
      params: meal_payload.to_json,
      headers: staff_headers(dual_manager)
    expect(response).to have_http_status(:created)
    expect(response.headers["X-Idempotent-Replay"]).to eq("true")
    expect(response.parsed_body.dig("exception", "metadata")).not_to have_key("workday_worked_seconds_at_capture")
    expect(response.parsed_body.dig("exception", "metadata")).not_to have_key("workday_worked_breakdown")
    expect(response.parsed_body.dig("shift", "policy_summary")).not_to have_key("workday_worked_seconds")
    expect(response.parsed_body.dig("shift", "policy_summary")).not_to have_key("workday_worked_breakdown")
    response.parsed_body.dig("shift", "exceptions").each do |nested_exc|
      expect(nested_exc["metadata"]).not_to have_key("workday_worked_seconds_at_capture")
      expect(nested_exc["metadata"]).not_to have_key("workday_worked_breakdown")
    end
    expect(response.body).not_to include("10800")
    expect(response.body).not_to include(dec9_south_id)

    # Live current-scope DTO on GET /shifts/:id accurately shows North's live 7200s
    get "/api/v1/admin/timekeeping_reviews/shifts/#{dec9_north_id}", headers: staff_headers(dual_manager)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("shift", "policy_summary", "workday_worked_seconds")).to eq(7200)
  end

  it "enforces effective-interval attestation context, versioned split-shift re-attestation, cross-date unpaid break guards, neighbor-OT concurrency tokens, and fractional duration bounds" do
    ctx = setup_groups_and_shifts!

    # 1. Effective-interval attestation context: neighbor originally on a later date moved by correction into shift_date (pushing shift_date > 6h)
    shift_date_str = ctx[:shift_date]
    later_date = Date.iso8601(shift_date_str) + 3.days
    neighbor_id = nil
    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject_a = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
      neighbor = TimekeepingShift.create!(
        company: company, clock_subject: subject_a, module_switch: activation,
        status: "completed", entry_source: "manual_recovery",
        clocked_in_at: Time.zone.parse("#{later_date.iso8601} 08:00:00 +10:00").utc,
        clocked_out_at: Time.zone.parse("#{later_date.iso8601} 10:00:00 +10:00").utc,
        clock_in_work_date: later_date, clock_out_work_date: later_date,
        workweek_started_on: later_date - later_date.wday.days, timezone: "Pacific/Guam", worked_seconds: 7200
      )
      neighbor_id = neighbor.id.to_s
    end

    # Capture shift_a's revision_token BEFORE correcting neighbor into shift_date
    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    shift_a_token_before_neighbor = response.parsed_body.dig("shift", "source_revision", "revision_token")

    # Correct neighbor into shift_date 15:00-17:00 (+2h -> 5.5h + 2h = 7.5h > 6h!)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{neighbor_id}", headers: staff_headers(manager_north)
    neighbor_token = response.parsed_body.dig("shift", "source_revision", "revision_token")
    post "/api/v1/admin/timekeeping_reviews/shifts/#{neighbor_id}/corrections",
      params: {
        action_key: "move-neighbor-to-dec5",
        corrected_clocked_in_at: "#{shift_date_str}T15:00:00+10:00",
        corrected_clocked_out_at: "#{shift_date_str}T17:00:00+10:00",
        reason: "Neighbor actually worked afternoon of shift date",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: neighbor_token
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)

    # Stale decision on shift_a using token from before neighbor moved into shift_date -> 409 stale_review_revision!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: {
        action_key: "stale-after-neighbor-move",
        review_status: "approved",
        reason: "Stale token",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: shift_a_token_before_neighbor
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("stale_review_revision")

    # Meal waiver attestation on shift_a now sees corrected neighbor (7.5h > 6h) and rejects!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "waiver-blocked-by-corrected-neighbor",
        exception_type: "meal_waiver",
        work_date: shift_date_str,
        reason: "Trying waiver after neighbor moved into shift date",
        evidence_summary: "Ref"
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("meal_waiver_ineligible_duration")

    # 2. Versioned split-shift re-attestation after material pair correction while retaining old evidence
    # Move neighbor to shift_date 22:30-23:30 so (shift_a 08:00-13:30, neighbor 22:30-23:30) forms 15.5h split pair!
    get "/api/v1/admin/timekeeping_reviews/shifts/#{neighbor_id}", headers: staff_headers(manager_north)
    neighbor_token_2 = response.parsed_body.dig("shift", "source_revision", "revision_token")
    post "/api/v1/admin/timekeeping_reviews/shifts/#{neighbor_id}/corrections",
      params: {
        action_key: "move-neighbor-to-split",
        corrected_clocked_in_at: "#{shift_date_str}T22:30:00+10:00",
        corrected_clocked_out_at: "#{shift_date_str}T23:30:00+10:00",
        reason: "Evening split shift",
        expected_correction_revision: 1,
        expected_decision_number: 0,
        expected_revision_token: neighbor_token_2
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)

    # Attest split-shift pair v1 (08:00-23:30)
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "split-v1-attest",
        exception_type: "split_shift_emergency",
        related_shift_id: neighbor_id,
        reason: "Emergency v1",
        evidence_summary: "Incident #V1"
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)

    # Duplicate attestation on SAME interval revision (even from reverse direction) -> 409 exception_already_recorded!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{neighbor_id}/exceptions/attest",
      params: {
        action_key: "split-v1-dup-reverse",
        exception_type: "split_shift_emergency",
        related_shift_id: ctx[:shift_a_id],
        reason: "Duplicate on same interval",
        evidence_summary: "Incident #V1-DUP"
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("exception_already_recorded")

    # Materially correct neighbor clock-out to 23:45 (new 15h45m interval!)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{neighbor_id}", headers: staff_headers(manager_north)
    neighbor_token_4 = response.parsed_body.dig("shift", "source_revision", "revision_token")
    post "/api/v1/admin/timekeeping_reviews/shifts/#{neighbor_id}/corrections",
      params: {
        action_key: "extend-neighbor-to-2345",
        corrected_clocked_in_at: "#{shift_date_str}T22:30:00+10:00",
        corrected_clocked_out_at: "#{shift_date_str}T23:45:00+10:00",
        reason: "Stayed 15m longer",
        expected_correction_revision: 2,
        expected_decision_number: 0,
        expected_revision_token: neighbor_token_4
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)

    # Old v1 attestation no longer approves the new 15h45m pair; re-attestation SUCCEEDS while retaining v1 row!
    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}", headers: staff_headers(manager_north)
    expect(response.parsed_body.dig("shift", "policy_summary", "split_shift_emergency_approved")).to be(false)

    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "split-v2-attest",
        exception_type: "split_shift_emergency",
        related_shift_id: neighbor_id,
        reason: "Re-attested extended emergency v2",
        evidence_summary: "Incident #V2"
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig("shift", "policy_summary", "split_shift_emergency_approved")).to be(true)

    TenantScope.with_company(company.id) do
      retained = TimekeepingShiftException.where(
        company_id: company.id,
        exception_type: "split_shift_emergency",
        authority_kind: "employer_attestation",
        shift_id: ctx[:shift_a_id],
        related_shift_id: neighbor_id
      )
      expect(retained.count).to eq(2)
    end

    # 3. Cross-midnight / cross-workweek unpaid break guard + exact interval allocation + fractional bound
    overnight_id = nil
    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject_a = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
      ov = TimekeepingShift.create!(
        company: company, clock_subject: subject_a, module_switch: activation,
        status: "completed", entry_source: "manual_recovery",
        clocked_in_at: Time.zone.parse("2026-12-12 20:00:00 +10:00").utc,
        clocked_out_at: Time.zone.parse("2026-12-13 04:00:00 +10:00").utc,
        clock_in_work_date: Date.new(2026, 12, 12), clock_out_work_date: Date.new(2026, 12, 13),
        workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
        worked_seconds: 27_000, paid_break_seconds: 900, unpaid_break_seconds: 1800
      )
      # 15m paid rest on Sun 01:00-01:15 + 30m qualifying unpaid meal on Sat 22:00-22:30
      TimekeepingBreak.create!(
        company: company, clock_subject: subject_a, employee: employee_a, shift: ov,
        module_switch: activation, actor_user: worker_a, employee_account_link: link_a,
        break_type: "unpaid_meal", capture_channel: "manual_recovery", status: "completed",
        started_at: Time.zone.parse("2026-12-12 22:00:00 +10:00").utc,
        ended_at: Time.zone.parse("2026-12-12 22:30:00 +10:00").utc,
        start_work_date: Date.new(2026, 12, 12), end_work_date: Date.new(2026, 12, 12),
        workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
        duration_seconds: 1800, fully_relieved: true, qualifying_unpaid_meal: true, paid: false,
        start_action_key: "ov-meal-s", end_action_key: "ov-meal-e"
      )
      TimekeepingBreak.create!(
        company: company, clock_subject: subject_a, employee: employee_a, shift: ov,
        module_switch: activation, actor_user: worker_a, employee_account_link: link_a,
        break_type: "paid_rest", capture_channel: "manual_recovery", status: "completed",
        started_at: Time.zone.parse("2026-12-13 01:00:00 +10:00").utc,
        ended_at: Time.zone.parse("2026-12-13 01:15:00 +10:00").utc,
        start_work_date: Date.new(2026, 12, 13), end_work_date: Date.new(2026, 12, 13),
        workweek_started_on: Date.new(2026, 12, 13), timezone: "Pacific/Guam",
        duration_seconds: 900, fully_relieved: nil, qualifying_unpaid_meal: false, paid: true,
        start_action_key: "ov-rest-s", end_action_key: "ov-rest-e"
      )
      overnight_id = ov.id.to_s
    end

    get "/api/v1/admin/timekeeping_reviews/shifts/#{overnight_id}", headers: staff_headers(manager_north)
    ov_token = response.parsed_body.dig("shift", "source_revision", "revision_token")

    # Aggregate-only unpaid deduction across Guam workweek boundary (3600s != recorded 1800s) -> 422 ambiguous_cross_date_unpaid_break!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{overnight_id}/corrections",
      params: {
        action_key: "ov-ambiguous-unpaid",
        corrected_clocked_in_at: "2026-12-12T20:00:00+10:00",
        corrected_clocked_out_at: "2026-12-13T04:00:00+10:00",
        corrected_paid_break_seconds: 900,
        corrected_unpaid_break_seconds: 3600,
        reason: "Aggregate unpaid deduction",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: ov_token
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("ambiguous_cross_date_unpaid_break")
    expect(response.parsed_body["recorded_qualifying_unpaid_break_seconds"]).to eq(1800)
    expect(response.parsed_body["guidance"]).to be_present

    # Keeping exact recorded 1800s unpaid meal succeeds and allocates exact 3.5h to Sat (Week 2026-12-06) and 4.0h to Sun (Week 2026-12-13)
    post "/api/v1/admin/timekeeping_reviews/shifts/#{overnight_id}/corrections",
      params: {
        action_key: "ov-exact-unpaid",
        corrected_clocked_in_at: "2026-12-12T20:00:00+10:00",
        corrected_clocked_out_at: "2026-12-13T04:30:00+10:00",
        corrected_paid_break_seconds: 900,
        corrected_unpaid_break_seconds: 1800,
        reason: "Extended Sunday end by 30m; unpaid meal unchanged",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: ov_token
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    ov_breakdown = response.parsed_body.dig("shift", "compensable_time", "workweek_breakdown")
    # Week 2026-12-06 includes shift_a (19_800s) + neighbor (4_500s) + exact 3.5h Sat portion (12_600s) = 36_900s
    expect(ov_breakdown.dig("2026-12-06", "worked_seconds")).to eq(36_900)
    expect(ov_breakdown.dig("2026-12-13", "worked_seconds")).to eq(16_200) # 4.5h on Sun (paid rest stays paid!)
    # Also verify shift's own workday breakdown: Sat = 3.5h (12_600s), Sun = 4.5h (16_200s)
    ov_days = response.parsed_body.dig("shift", "policy_summary", "workday_worked_breakdown")
    expect(ov_days["2026-12-12"]).to eq(12_600)
    expect(ov_days["2026-12-13"]).to eq(16_200)

    # 4. Fractional duration bound alignment: 0.4s rounds to 0 (1s rejected by model AND DB); 0.5s rounds to 1 (1s allowed, 2s rejected)
    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      ov_shift = TimekeepingShift.find(overnight_id)
      base_t = Time.zone.parse("2026-12-12 20:00:00 +10:00").utc
      # 0.4s interval with worked_seconds: 1 -> rejected by DB check constraint tk_shift_corrections_worked_bound_check
      expect do
        TimekeepingShiftCorrection.transaction(requires_new: true) do
          TimekeepingShiftCorrection.insert_all!([
            {
              company_id: company.id,
              clock_subject_id: ov_shift.clock_subject_id,
              employee_id: employee_a.id,
              shift_id: ov_shift.id,
              module_switch_id: activation.id,
              review_group_id: ctx[:north_group_id],
              actor_user_id: manager_north.id,
              revision_number: 2,
              supersedes_correction_id: ov_shift.corrections.latest_first.first!.id,
              corrected_clocked_in_at: base_t,
              corrected_clocked_out_at: base_t + 0.4,
              corrected_clock_in_work_date: Date.new(2026, 12, 12),
              corrected_clock_out_work_date: Date.new(2026, 12, 12),
              corrected_workweek_started_on: Date.new(2026, 12, 6),
              timezone: "Pacific/Guam",
              corrected_paid_break_seconds: 0,
              corrected_unpaid_break_seconds: 0,
              corrected_worked_seconds: 1,
              reason: "Fractional 0.4s bound check",
              action_key: "frac-bound-04",
              request_fingerprint: "a" * 64,
              recorded_at: Time.current,
              metadata: {},
              created_at: Time.current
            }
          ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /tk_shift_corrections_worked_bound_check/)

      # 0.5s interval with worked_seconds: 1 -> allowed by model validation and DB check
      valid_half_sec = TimekeepingShiftCorrection.new(
        company: company,
        clock_subject: ov_shift.clock_subject,
        employee: employee_a,
        shift: ov_shift,
        module_switch: activation,
        review_group_id: ctx[:north_group_id],
        actor_user: manager_north,
        revision_number: 2,
        supersedes_correction: ov_shift.corrections.latest_first.first!,
        corrected_clocked_in_at: base_t,
        corrected_clocked_out_at: base_t + 0.5,
        corrected_clock_in_work_date: Date.new(2026, 12, 12),
        corrected_clock_out_work_date: Date.new(2026, 12, 12),
        corrected_workweek_started_on: Date.new(2026, 12, 6),
        timezone: "Pacific/Guam",
        corrected_paid_break_seconds: 0,
        corrected_unpaid_break_seconds: 0,
        corrected_worked_seconds: 1,
        reason: "Fractional 0.5s bound check",
        action_key: "frac-bound-05",
        request_fingerprint: "b" * 64,
        recorded_at: Time.current
      )
      expect(valid_half_sec).to be_valid
      valid_half_sec.save!
    end

    # 5. Passage of clock time alone & unrelated earlier-week history do NOT stale an open-shift decision!
    open_id = nil
    travel_to Time.zone.parse("2026-12-14 09:00:00 +10:00") do
      post "/api/v1/employee/clock/in",
        params: { action_key: "open-clock-time-in", site_id: ctx[:site_id], work_category_id: ctx[:category_id] }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:created)
      open_id = response.parsed_body.dig("shift", "id")

      get "/api/v1/admin/timekeeping_reviews/shifts/#{open_id}", headers: staff_headers(manager_north)
      @open_token_t0 = response.parsed_body.dig("shift", "source_revision", "revision_token")
    end

    # Advance clock by 20 minutes (same Guam day) -> token MUST remain identical so open-shift needs_correction succeeds!
    travel_to Time.zone.parse("2026-12-14 09:20:00 +10:00") do
      post "/api/v1/admin/timekeeping_reviews/shifts/#{open_id}/decisions",
        params: {
          action_key: "open-needs-corr-after-20m",
          review_status: "needs_correction",
          reason: "Flagging open shift for review",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: @open_token_t0
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:created)
    end
  end

  it "conserves cross-workweek corrected worked time when an original qualifying meal is restored as paid, retains exact meal alongside paid rest, and fails safely on preexisting ambiguous deductions" do
    ctx = setup_groups_and_shifts!

    # Create a real Guam CompanyWorkweek starting on Sunday (weekday 0)
    TenantScope.with_company(company.id) do
      CompanyWorkweek.where(company_id: company.id).delete_all
      CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 11, 1),
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: org_admin,
        confirmed_at: Time.current,
        notes: "Confirmed Guam Sunday workweek"
      )
    end

    # Distinct Test A: Overnight shift crossing Sat Dec 12 (week 2026-12-06) -> Sun Dec 13 (week 2026-12-13)
    # with an original 30m qualifying unpaid meal on Sat 22:00-22:30 explicitly restored as paid (unpaid_break_seconds: 0).
    restore_shift_id = nil
    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject_a = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
      s = TimekeepingShift.create!(
        company: company, clock_subject: subject_a, module_switch: activation,
        status: "completed", entry_source: "manual_recovery",
        clocked_in_at: Time.zone.parse("2026-12-12 20:00:00 +10:00").utc,
        clocked_out_at: Time.zone.parse("2026-12-13 04:00:00 +10:00").utc,
        clock_in_work_date: Date.new(2026, 12, 12), clock_out_work_date: Date.new(2026, 12, 13),
        workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
        worked_seconds: 27_000, paid_break_seconds: 0, unpaid_break_seconds: 1800
      )
      TimekeepingBreak.create!(
        company: company, clock_subject: subject_a, employee: employee_a, shift: s,
        module_switch: activation, actor_user: worker_a, employee_account_link: link_a,
        break_type: "unpaid_meal", capture_channel: "manual_recovery", status: "completed",
        started_at: Time.zone.parse("2026-12-12 22:00:00 +10:00").utc,
        ended_at: Time.zone.parse("2026-12-12 22:30:00 +10:00").utc,
        start_work_date: Date.new(2026, 12, 12), end_work_date: Date.new(2026, 12, 12),
        workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
        duration_seconds: 1800, fully_relieved: true, qualifying_unpaid_meal: true, paid: false,
        start_action_key: "restore-meal-s", end_action_key: "restore-meal-e"
      )
      restore_shift_id = s.id.to_s
    end

    get "/api/v1/admin/timekeeping_reviews/shifts/#{restore_shift_id}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    restore_token = response.parsed_body.dig("shift", "source_revision", "revision_token")

    post "/api/v1/admin/timekeeping_reviews/shifts/#{restore_shift_id}/corrections",
      params: {
        action_key: "restore-meal-as-paid-0",
        corrected_clocked_in_at: "2026-12-12T20:00:00+10:00",
        corrected_clocked_out_at: "2026-12-13T04:00:00+10:00",
        corrected_paid_break_seconds: 1800,
        corrected_unpaid_break_seconds: 0,
        reason: "Worker was interrupted during meal; restored full 30m as paid compensable time",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: restore_token
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    restored = response.parsed_body["shift"]
    expect(restored.dig("effective", "worked_seconds")).to eq(28_800)
    expect(restored.dig("policy_summary", "qualifying_unpaid_meal_taken")).to be(false)
    # Full 4.0h (14_400s) on Saturday + full 4.0h (14_400s) on Sunday = 28_800s conserved!
    expect(restored.dig("policy_summary", "workday_worked_breakdown", "2026-12-12")).to eq(14_400)
    expect(restored.dig("policy_summary", "workday_worked_breakdown", "2026-12-13")).to eq(14_400)
    # Workweek 2026-12-06 = shift_a (19_800s on Dec 6) + full Sat 4.0h (14_400s) = 34_200s; week 2026-12-13 = Sun 4.0h (14_400s)
    expect(restored.dig("compensable_time", "workweek_breakdown", "2026-12-06", "worked_seconds")).to eq(34_200)
    expect(restored.dig("compensable_time", "workweek_breakdown", "2026-12-13", "worked_seconds")).to eq(14_400)

    # Distinct Test B: Overnight shift crossing Sat Dec 19 (week 2026-12-13) -> Sun Dec 20 (week 2026-12-20)
    # with exact retained 30m unpaid meal on Sat 22:00-22:30 AND 15m paid rest on Sun 01:00-01:15.
    retained_shift_id = nil
    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject_a = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
      s = TimekeepingShift.create!(
        company: company, clock_subject: subject_a, module_switch: activation,
        status: "completed", entry_source: "manual_recovery",
        clocked_in_at: Time.zone.parse("2026-12-19 20:00:00 +10:00").utc,
        clocked_out_at: Time.zone.parse("2026-12-20 04:00:00 +10:00").utc,
        clock_in_work_date: Date.new(2026, 12, 19), clock_out_work_date: Date.new(2026, 12, 20),
        workweek_started_on: Date.new(2026, 12, 13), timezone: "Pacific/Guam",
        worked_seconds: 27_000, paid_break_seconds: 900, unpaid_break_seconds: 1800
      )
      TimekeepingBreak.create!(
        company: company, clock_subject: subject_a, employee: employee_a, shift: s,
        module_switch: activation, actor_user: worker_a, employee_account_link: link_a,
        break_type: "unpaid_meal", capture_channel: "manual_recovery", status: "completed",
        started_at: Time.zone.parse("2026-12-19 22:00:00 +10:00").utc,
        ended_at: Time.zone.parse("2026-12-19 22:30:00 +10:00").utc,
        start_work_date: Date.new(2026, 12, 19), end_work_date: Date.new(2026, 12, 19),
        workweek_started_on: Date.new(2026, 12, 13), timezone: "Pacific/Guam",
        duration_seconds: 1800, fully_relieved: true, qualifying_unpaid_meal: true, paid: false,
        start_action_key: "retain-meal-s", end_action_key: "retain-meal-e"
      )
      TimekeepingBreak.create!(
        company: company, clock_subject: subject_a, employee: employee_a, shift: s,
        module_switch: activation, actor_user: worker_a, employee_account_link: link_a,
        break_type: "paid_rest", capture_channel: "manual_recovery", status: "completed",
        started_at: Time.zone.parse("2026-12-20 01:00:00 +10:00").utc,
        ended_at: Time.zone.parse("2026-12-20 01:15:00 +10:00").utc,
        start_work_date: Date.new(2026, 12, 20), end_work_date: Date.new(2026, 12, 20),
        workweek_started_on: Date.new(2026, 12, 20), timezone: "Pacific/Guam",
        duration_seconds: 900, fully_relieved: nil, qualifying_unpaid_meal: false, paid: true,
        start_action_key: "retain-rest-s", end_action_key: "retain-rest-e"
      )
      retained_shift_id = s.id.to_s
    end

    get "/api/v1/admin/timekeeping_reviews/shifts/#{retained_shift_id}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    retain_token = response.parsed_body.dig("shift", "source_revision", "revision_token")

    post "/api/v1/admin/timekeeping_reviews/shifts/#{retained_shift_id}/corrections",
      params: {
        action_key: "retain-meal-and-paid-rest",
        corrected_clocked_in_at: "2026-12-19T20:00:00+10:00",
        corrected_clocked_out_at: "2026-12-20T04:30:00+10:00",
        corrected_paid_break_seconds: 900,
        corrected_unpaid_break_seconds: 1800,
        reason: "Extended Sunday clock-out by 30m; kept exact meal and paid rest",
        expected_correction_revision: 0,
        expected_decision_number: 0,
        expected_revision_token: retain_token
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    retained = response.parsed_body["shift"]
    expect(retained.dig("effective", "worked_seconds")).to eq(28_800)
    # Sat gets 3.5h (12_600s) with exact meal deduction; Sun gets full 4.5h (16_200s) with paid rest untouched!
    expect(retained.dig("policy_summary", "workday_worked_breakdown", "2026-12-19")).to eq(12_600)
    expect(retained.dig("policy_summary", "workday_worked_breakdown", "2026-12-20")).to eq(16_200)
    # Week 2026-12-13 = Sun Dec 13 (14_400s) + Sat Dec 19 (12_600s) = 27_000s; Week 2026-12-20 = Sun Dec 20 (16_200s)
    expect(retained.dig("compensable_time", "workweek_breakdown", "2026-12-13", "worked_seconds")).to eq(27_000)
    expect(retained.dig("compensable_time", "workweek_breakdown", "2026-12-20", "worked_seconds")).to eq(16_200)

    # Preexisting ambiguous cross-date corrected deduction in DB fails safely (422) without contradictory allocation
    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      s = TimekeepingShift.find(retained_shift_id)
      prior_corr = s.corrections.latest_first.first!
      TimekeepingShiftCorrection.create!(
        company: company, clock_subject: s.clock_subject, employee: employee_a, shift: s,
        module_switch: activation, review_group_id: ctx[:north_group_id], actor_user: manager_north,
        revision_number: 2, supersedes_correction: prior_corr,
        corrected_clocked_in_at: Time.zone.parse("2026-12-19 20:00:00 +10:00").utc,
        corrected_clocked_out_at: Time.zone.parse("2026-12-20 04:30:00 +10:00").utc,
        corrected_clock_in_work_date: Date.new(2026, 12, 19),
        corrected_clock_out_work_date: Date.new(2026, 12, 20),
        corrected_workweek_started_on: Date.new(2026, 12, 13),
        timezone: "Pacific/Guam",
        corrected_paid_break_seconds: 900, corrected_unpaid_break_seconds: 2400, corrected_worked_seconds: 28_200,
        reason: "Legacy ambiguous cross-date unpaid deduction",
        action_key: "legacy-ambiguous-corr", request_fingerprint: "d" * 64, recorded_at: Time.current
      )
    end

    get "/api/v1/admin/timekeeping_reviews/shifts/#{retained_shift_id}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("ambiguous_cross_date_unpaid_break")
  end

  it "invalidates revision tokens on midweek workweek policy confirmation and open-neighbor overtime crossing without DB write, without churning on unrelated time passage" do
    ctx = setup_groups_and_shifts!

    # Set up unconfirmed Sunday-start workweek effective 2026-12-13
    target_shift_id = nil
    TenantScope.with_company(company.id) do
      CompanyWorkweek.where(company_id: company.id).delete_all
      CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 12, 13),
        source: "production_inferred",
        confirmation_status: "needs_confirmation"
      )
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject_a = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
      # 4 x 9h = 36h completed shifts in week 2026-12-13 (Mon-Thu Dec 14-17)
      [ 14, 15, 16, 17 ].each do |day|
        s = TimekeepingShift.create!(
          company: company, clock_subject: subject_a, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: Time.zone.parse("2026-12-#{day} 08:00:00 +10:00").utc,
          clocked_out_at: Time.zone.parse("2026-12-#{day} 17:00:00 +10:00").utc,
          clock_in_work_date: Date.new(2026, 12, day), clock_out_work_date: Date.new(2026, 12, day),
          workweek_started_on: Date.new(2026, 12, 13), timezone: "Pacific/Guam",
          worked_seconds: 9 * 3600
        )
        target_shift_id = s.id.to_s if day == 17
      end
      # Open neighbor shift started Friday Dec 18 at 08:00 (no clock-out!)
      TimekeepingShift.create!(
        company: company, clock_subject: subject_a, module_switch: activation,
        status: "working", entry_source: "phone",
        clocked_in_at: Time.zone.parse("2026-12-18 08:00:00 +10:00").utc,
        clocked_out_at: nil,
        clock_in_work_date: Date.new(2026, 12, 18), clock_out_work_date: nil,
        workweek_started_on: Date.new(2026, 12, 13), timezone: "Pacific/Guam",
        worked_seconds: nil
      )
    end

    token_before_midweek_confirm = nil
    travel_to Time.zone.parse("2026-12-18 11:00:00 +10:00") do
      get "/api/v1/admin/timekeeping_reviews/shifts/#{target_shift_id}", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("shift", "pay_policy", "workweek", "confirmation_status")).to eq("needs_confirmation")
      expect(response.parsed_body.dig("shift", "compensable_time", "overtime_flagged")).to be(false)
      token_before_midweek_confirm = response.parsed_body.dig("shift", "source_revision", "revision_token")
    end

    # 1. Midweek workweek policy confirmation with the SAME starts_on_weekday (0) effective Wed Dec 16 -> MUST invalidate stale token!
    TenantScope.with_company(company.id) do
      CompanyWorkweek.where(company_id: company.id, ends_on: nil).update_all(ends_on: Date.new(2026, 12, 15))
      CompanyWorkweek.create!(
        company: company,
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 12, 16),
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: org_admin,
        confirmed_at: Time.current,
        notes: "Midweek workweek confirmation"
      )
    end

    token_under_ot = nil
    travel_to Time.zone.parse("2026-12-18 11:00:00 +10:00") do
      post "/api/v1/admin/timekeeping_reviews/shifts/#{target_shift_id}/decisions",
        params: {
          action_key: "stale-before-midweek-confirm",
          review_status: "approved",
          reason: "Stale before midweek confirmation",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: token_before_midweek_confirm
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("stale_review_revision")

      get "/api/v1/admin/timekeeping_reviews/shifts/#{target_shift_id}", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("shift", "pay_policy", "workweek", "confirmation_status")).to eq("confirmed")
      token_under_ot = response.parsed_body.dig("shift", "source_revision", "revision_token")
      expect(token_under_ot).not_to eq(token_before_midweek_confirm)
    end

    # 2. Unrelated time passage (11:00 -> 11:20, total 39h -> 39h20m, still < 40h, NO DB write) -> MUST NOT churn revision token!
    travel_to Time.zone.parse("2026-12-18 11:20:00 +10:00") do
      get "/api/v1/admin/timekeeping_reviews/shifts/#{target_shift_id}", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("shift", "source_revision", "revision_token")).to eq(token_under_ot)
    end

    # 3. Open neighbor accrues past 40h OT threshold (12:30 => 36h + 4.5h = 40.5h, NO DB write) -> MUST invalidate stale token!
    token_over_ot = nil
    travel_to Time.zone.parse("2026-12-18 12:30:00 +10:00") do
      post "/api/v1/admin/timekeeping_reviews/shifts/#{target_shift_id}/decisions",
        params: {
          action_key: "stale-before-open-ot-crossing",
          review_status: "approved",
          reason: "Stale token from before open neighbor crossed 40h",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: token_under_ot
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("stale_review_revision")

      get "/api/v1/admin/timekeeping_reviews/shifts/#{target_shift_id}", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("shift", "compensable_time", "overtime_flagged")).to be(true)
      token_over_ot = response.parsed_body.dig("shift", "source_revision", "revision_token")
      expect(token_over_ot).not_to eq(token_under_ot)
    end

    # 4. Further unrelated time passage after crossing (12:30 -> 12:45, 40.5h -> 40.75h, NO DB write) -> MUST NOT churn token!
    travel_to Time.zone.parse("2026-12-18 12:45:00 +10:00") do
      get "/api/v1/admin/timekeeping_reviews/shifts/#{target_shift_id}", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("shift", "source_revision", "revision_token")).to eq(token_over_ot)
    end
  end
end
