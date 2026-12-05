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
    ENV[DemoOutbound::ENV_KEY] = "ana.rev@demo-clock.example,ben.rev@demo-clock.example,carla.rev@demo-clock.example"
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
    expect(shift_row["has_exceptions"]).to be(true)
    expect(shift_row.dig("original", "worked_seconds")).to eq(19_800)
    expect(shift_row.dig("compensable_time", "known_compensable_worked_seconds")).to eq(19_800)
    expect(shift_row.dig("pay_policy", "work_profile", "pay_basis")).to eq("hourly")
    expect(shift_row.dig("pay_policy", "work_profile", "overtime_status")).to eq("nonexempt")
    expect(shift_row.dig("source_revision", "correction_revision")).to eq(0)
    expect(shift_row.dig("source_revision", "decision_number")).to eq(0)

    # Record decision #1 with OT denied_unauthorized: known compensable time stays intact!
    decision_payload = {
      action_key: "decide-a-1",
      review_status: "approved",
      overtime_authorization_status: "denied_unauthorized",
      reason: "Worked time verified; overtime was not pre-authorized.",
      expected_correction_revision: 0,
      expected_decision_number: 0
    }
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: decision_payload.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    dec1 = response.parsed_body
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
        expected_decision_number: 0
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
        expected_decision_number: 1
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    corr1 = response.parsed_body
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
        expected_decision_number: 1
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
        expected_decision_number: 0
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
        expected_decision_number: 0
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
        expected_decision_number: 0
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
    expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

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
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
      params: {
        action_key: "overlap-cross-group-corr",
        corrected_clocked_in_at: "#{ctx[:shift_date]}T08:00:00+10:00",
        corrected_clocked_out_at: "#{ctx[:shift_date]}T22:00:00+10:00",
        reason: "Overlap test",
        expected_correction_revision: 0,
        expected_decision_number: 0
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

    # 1. Approve shift A (rev 0), then correct it -> status reverts to pending in filters & summary while retaining decision #1
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
      params: {
        action_key: "stale-test-dec-1",
        review_status: "approved",
        reason: "Initial approval of 5.5h shift",
        expected_correction_revision: 0,
        expected_decision_number: 0
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)

    # Correction expands shift A from 5.5h to 7.0h (>6h meal waiver cap!)
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
      params: {
        action_key: "stale-test-corr-1",
        corrected_clocked_in_at: "#{ctx[:shift_date]}T08:00:00+10:00",
        corrected_clocked_out_at: "#{ctx[:shift_date]}T15:00:00+10:00",
        reason: "Worker worked 7h total",
        expected_correction_revision: 0,
        expected_decision_number: 1
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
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
        expected_decision_number: 1
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)

    # Identical retry of stale-test-corr-1 (omitted breaks) STILL replays prior rev 1 even after rev 2 changed breaks!
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
      params: {
        action_key: "stale-test-corr-1",
        corrected_clocked_in_at: "#{ctx[:shift_date]}T08:00:00+10:00",
        corrected_clocked_out_at: "#{ctx[:shift_date]}T15:00:00+10:00",
        reason: "Worker worked 7h total",
        expected_correction_revision: 0,
        expected_decision_number: 1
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
        expected_decision_number: 1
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

    post "/api/v1/admin/timekeeping_reviews/shifts/#{open_shift_id}/decisions",
      params: {
        action_key: "open-shift-approve-blocked",
        review_status: "approved",
        reason: "Cannot approve open shift",
        expected_correction_revision: 0,
        expected_decision_number: 0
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
        expected_decision_number: 0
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
        expected_decision_number: 0
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:forbidden)
  end
end
