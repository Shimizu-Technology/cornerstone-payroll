# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin timekeeping shift review and corrections", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers
  include PeriodOwnershipFenceHelpers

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
    ENV[DemoOutbound::ENV_KEY] = "ana.rev@demo-clock.example,ben.rev@demo-clock.example,carla.rev@demo-clock.example,viewer.rev@demo-clock.example,maya.cross@demo-clock.example"
    # Install the portal profile and module before the fixed Guam scenarios.
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 6, 7, 30))
    example.run
  ensure
    travel_back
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

  def fetch_shift_revision_token(shift_id, actor)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers(actor)
    expect(response).to have_http_status(:ok), "expected 200 fetching revision token, got #{response.status}: #{response.body}"
    response.parsed_body.dig("shift", "source_revision", "revision_token")
  end

  def setup_groups_and_shifts!(shift_date: PayrollBusinessClock.today.iso8601)
    site_id = nil
    category_id = nil
    north_group_id = nil
    south_group_id = nil

    # 1. Operator sets up catalog + worker assignments + reviewer assignments on the pinned Guam day
    travel_to Time.zone.parse("#{shift_date} 07:00:00 +10:00") do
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
    end

    # 2. Worker A clocks a 5.5h shift with a worker-reported meal waiver, and Worker B clocks a shift in South group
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
    # Plain words: who already reviewed it, never "review evidence" (row 13).
    expect(response.parsed_body).to include("change" => "review_decision", "changed_by" => manager_north.name)
    expect(response.parsed_body["error"]).to start_with("This shift changed after you opened it: #{manager_north.name} already reviewed it at ")
    TenantScope.with_company(company.id) do
      expect(TimekeepingShiftReviewDecision.where(shift_id: ctx[:shift_a_id]).count).to eq(1)
    end

    # Append-only correction preserves original shift & punches untouched in DB!
    travel_to Time.zone.parse("#{ctx[:shift_date]} 23:55:00 +10:00") do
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
    end
    corr1 = response.parsed_body
    after_corr1_token = corr1.dig("shift", "source_revision", "revision_token")
    expect(corr1.dig("correction", "revision_number")).to eq(1)
    expect(corr1.dig("correction", "corrected_worked_seconds")).to eq(21_600)
    corrected_entry = TenantScope.as_system(reason: "Read the activity entry") { activity_changes("timekeeping_shift_review#correct") }
    expect(corrected_entry).to include(a_string_matching(/\AClock out: .* → .*2:00 PM\z/), a_string_matching(/\AHours worked: .* → 6h 00m\z/))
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
        evidence_summary: "Signed mutual meal waiver on file.",
        expected_revision_token: dec2.dig("shift", "source_revision", "revision_token")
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

    # Sign in as only looks: making someone a reviewer is their access.
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{other_group_id}/reviewers",
      params: { user_id: cross_org_reviewer.id }.to_json,
      headers: staff_headers(cross_org_admin, target_company: other_demo_company,
        extra: bearer(cross_org_admin.clerk_id, act: { "sub" => "user_rev_support" }))
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to eq("error" => SupportSessionRefusal::ACCESS_MESSAGE, "code" => "impersonated")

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

    # Sign in as can't end it either; the reviewer keeps access.
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{ctx[:north_group_id]}/reviewers/#{manager_north.id}/revoke",
      params: {}.to_json,
      headers: staff_headers(org_admin, extra: bearer(org_admin.clerk_id, act: { "sub" => "user_rev_support" }))
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("impersonated")
    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)

    # Revoking reviewer assignment immediately blocks subsequent reads
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{ctx[:north_group_id]}/reviewers/#{manager_north.id}/revoke",
      params: {}.to_json,
      headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok)

    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("reviewer_scope_required")
  end

  describe "under the dated period ownership fence (p3.16, #889)" do
    def correct!(ctx, key:, clocked_in_at:, clocked_out_at:, token:, revision: 0)
      travel_to Time.zone.parse("#{ctx[:shift_date]} 23:55:00 +10:00") do
        post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
          params: {
            action_key: key, corrected_clocked_in_at: clocked_in_at, corrected_clocked_out_at: clocked_out_at,
            corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, reason: "Worker stayed after the phone battery died.",
            expected_correction_revision: revision, expected_decision_number: 0, expected_revision_token: token
          }.to_json,
          headers: staff_headers(manager_north)
      end
    end

    it "refuses a correction that would move a shift across native_effective_on, and allows one that stays on native dates" do
      ctx = setup_groups_and_shifts!
      token = fetch_shift_revision_token(ctx[:shift_a_id], manager_north)
      shift_date = Date.iso8601(ctx[:shift_date])
      force_fence!(company, org_admin, state: "native_active", effective_on: shift_date)

      correct!(ctx, key: "fence-cross", clocked_in_at: "#{shift_date - 1}T23:00:00+10:00", clocked_out_at: "#{shift_date}T14:00:00+10:00", token: token)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "period_ownership_fence_blocked", "state" => "native_active")
      expect(TenantScope.with_company(company.id) { TimekeepingShiftCorrection.where(shift_id: ctx[:shift_a_id]).count }).to eq(0)

      correct!(ctx, key: "fence-stay", clocked_in_at: "#{shift_date}T08:00:00+10:00", clocked_out_at: "#{shift_date}T14:00:00+10:00", token: token)
      expect(response).to have_http_status(:created), response.body
    end

    it "refuses correcting a shift away from the legacy date its latest correction put it on" do
      ctx = setup_groups_and_shifts!
      shift_date = Date.iso8601(ctx[:shift_date])
      # Before the fence, the shift is corrected onto the day before.
      correct!(ctx, key: "fence-move-back", clocked_in_at: "#{shift_date - 1}T08:00:00+10:00", clocked_out_at: "#{shift_date - 1}T14:00:00+10:00",
        token: fetch_shift_revision_token(ctx[:shift_a_id], manager_north))
      expect(response).to have_http_status(:created), response.body

      force_fence!(company, org_admin, state: "native_active", effective_on: shift_date)
      # Moving it back onto native dates would supersede effective time on a legacy date.
      correct!(ctx, key: "fence-move-forward", clocked_in_at: "#{shift_date}T08:00:00+10:00", clocked_out_at: "#{shift_date}T14:00:00+10:00",
        token: fetch_shift_revision_token(ctx[:shift_a_id], manager_north), revision: 1)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "period_ownership_fence_blocked", "state" => "native_active")
      expect(TenantScope.with_company(company.id) { TimekeepingShiftCorrection.where(shift_id: ctx[:shift_a_id]).count }).to eq(1)
    end

    it "refuses a correction of a shift on a date the external source still owns, in every state" do
      ctx = setup_groups_and_shifts!
      token = fetch_shift_revision_token(ctx[:shift_a_id], manager_north)
      shift_date = Date.iso8601(ctx[:shift_date])
      force_fence!(company, org_admin, state: "activating_native", effective_on: shift_date + 7)

      correct!(ctx, key: "fence-legacy", clocked_in_at: "#{shift_date}T08:00:00+10:00", clocked_out_at: "#{shift_date}T14:00:00+10:00", token: token)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["code"]).to eq("period_ownership_fence_blocked")
    end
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
      expect(response.parsed_body.keys).to contain_exactly("code", "error")
      expect(response.parsed_body["error"]).to eq("You are not assigned to the review group for the paired shift.")
    end

    # Omitting related_shift_id also denies without disclosing inaccessible paired shift ID
    shift_a_token_for_auto = fetch_shift_revision_token(ctx[:shift_a_id], manager_north)
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "split-cross-group-auto-deny",
        exception_type: "split_shift_emergency",
        reason: "Auto-pair cross-group attempt",
        evidence_summary: "Ref",
        expected_revision_token: shift_a_token_for_auto
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("review_group_unauthorized")
    expect(response.parsed_body.keys).to contain_exactly("code", "error")
    expect(response.parsed_body["error"]).to eq("You are not assigned to the review group for the paired shift.")

    # Correcting North shift A to overlap South shift does NOT disclose South shift ID
    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    shift_a_token = response.parsed_body.dig("shift", "source_revision", "revision_token")

    travel_to Time.zone.parse("#{ctx[:shift_date]} 23:55:00 +10:00") do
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
      # Nothing about the other group's shift: no ID, time or date.
      expect(response.parsed_body).to eq("code" => "overlapping_shift", "error" => "This overlaps another shift for this worker.")
    end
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
    travel_to Time.zone.parse("#{ctx[:shift_date]} 23:55:00 +10:00") do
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
    end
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
        evidence_summary: "Should fail because corrected shift is 7h",
        expected_revision_token: token_2
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("meal_waiver_ineligible_duration")

    # Correct back to 5.5h with different break seconds, then test stable retry of stale-test-corr-1 (which omitted breaks!)
    travel_to Time.zone.parse("#{ctx[:shift_date]} 23:55:00 +10:00") do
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
    end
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
    token_4 = response.parsed_body.dig("shift", "source_revision", "revision_token")

    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "attest-invalidates-dec-2",
        exception_type: "meal_waiver",
        work_date: ctx[:shift_date],
        reason: "Attesting meal waiver on 5.5h shift",
        evidence_summary: "Signed waiver",
        expected_revision_token: token_4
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
    # No stretch runs past 5 hours: the 1-hour off-clock gap between 12:00 and 13:00 is the lunch.
    expect(detail.dig("policy_summary", "meal_required")).to be(false)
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
    expect(detail.fetch("exceptions").flat_map { |row| row.values_at("shift_id", "related_shift_id") })
      .not_to include(south_same_day_shift_id)

    # 2. Meal waiver attestation on north_shift is rejected (true internal workday > 6h), and error details do NOT leak South's 3h!
    north_token_before_waiver = fetch_shift_revision_token(north_shift_id, manager_north)
    post "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}/exceptions/attest",
      params: {
        action_key: "iso-meal-waiver-deny",
        exception_type: "meal_waiver",
        work_date: "2026-12-05",
        reason: "Attempt waiver",
        evidence_summary: "Ref",
        expected_revision_token: north_token_before_waiver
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
    north_token_for_split = fetch_shift_revision_token(north_shift_id, manager_north)
    post "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}/exceptions/attest",
      params: {
        action_key: "sym-split-attest-1",
        exception_type: "split_shift_emergency",
        related_shift_id: north_split_b_id,
        reason: "Typhoon emergency coverage",
        evidence_summary: "Incident #914-SYM",
        expected_revision_token: north_token_for_split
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
    dec9_token_1 = fetch_shift_revision_token(dec9_north_id, dual_manager)
    meal_payload = {
      action_key: "dual-d9-meal-replay",
      exception_type: "meal_waiver",
      work_date: "2026-12-09",
      reason: "3h workday waiver",
      evidence_summary: "Waiver #D9",
      expected_revision_token: dec9_token_1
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

    dec9_token_2 = fetch_shift_revision_token(dec9_north_id, dual_manager)
    auto_split_payload = {
      action_key: "dual-d9-split-auto",
      exception_type: "split_shift_emergency",
      reason: "Auto-resolved split pair across North and South",
      evidence_summary: "Incident #D9-SPLIT",
      expected_revision_token: dec9_token_2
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
    expect(response.parsed_body.dig("shift", "exceptions").flat_map { |row| row.values_at("shift_id", "related_shift_id") })
      .not_to include(dec9_south_id)
    response.parsed_body.dig("shift", "policy_summary", "workday_meal_waivers").to_h.each_value do |day|
      expect(day).not_to have_key("worked_seconds")
    end

    # Live current-scope DTO on GET /shifts/:id accurately shows North's live 7200s
    get "/api/v1/admin/timekeeping_reviews/shifts/#{dec9_north_id}", headers: staff_headers(dual_manager)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("shift", "policy_summary", "workday_worked_seconds")).to eq(7200)
  end

  it "keeps a minor's 4-hour break flag across review groups without showing the out-of-group span length" do
    ctx = setup_groups_and_shifts!
    minor = create(:employee, company: company, department: nil, first_name: "Kai", last_name: "Student",
      employment_type: "hourly", date_of_birth: Date.new(2010, 3, 1))
    north_shift = nil

    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject = TimekeepingClockSubject.create!(company: company, employee: minor, subject_kind: "employee")
      site = TimekeepingSite.find(ctx[:site_id])
      cat = TimekeepingWorkCategory.find(ctx[:category_id])
      assignment = TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: subject, employee: minor, review_group_id: ctx[:north_group_id], version: 1,
        status: "active", assigned_by_user: org_admin, assigned_at: Time.zone.parse("2026-11-28 00:00:00 +10:00").utc
      )
      TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: site)
      TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: cat)
      worker = create(:user, role: :portal_employee, organization: organization, company: company, name: "Kai Student",
        email: "maya.cross@demo-clock.example", clerk_id: "user_rev_kai_student")
      link = EmployeeAccountLink.create!(user: worker, company: company, employee: minor, status: "active")

      make_shift = lambda do |in_str, out_str, group_id, key|
        s_in = Time.zone.parse(in_str).utc
        s_out = Time.zone.parse(out_str).utc
        day = PayrollBusinessClock.date_for(s_in)
        row = TimekeepingShift.create!(
          company: company, clock_subject: subject, module_switch: activation, status: "completed", entry_source: "manual_recovery",
          clocked_in_at: s_in, clocked_out_at: s_out, clock_in_work_date: day, clock_out_work_date: day,
          workweek_started_on: day - day.wday.days, timezone: "Pacific/Guam",
          worked_seconds: TimekeepingShift.rounded_interval_seconds(s_in, s_out)
        )
        punch = TimekeepingPunch.create!(
          company: company, clock_subject: subject, employee: minor, shift: row, module_switch: activation, actor_user: worker,
          employee_account_link: link, punch_type: "clock_in", capture_channel: "phone", occurred_at: s_in, work_date: day,
          workweek_started_on: day - day.wday.days, timezone: "Pacific/Guam", client_action_key: "wb3-minor-#{key}"
        )
        TimekeepingWorkChoiceRecord.create!(
          company: company, clock_subject: subject, employee: minor, shift: row, punch: punch, punch_type: "clock_in",
          module_switch: activation, worker_assignment: assignment, assignment_version: assignment.version, site: site,
          work_category: cat, review_group_id: group_id, capture_channel: "phone", actor_user: worker, employee_account_link: link,
          site_name_snapshot: site.name, work_category_name_snapshot: cat.name, recorded_at: s_in, work_date: day,
          timezone: "Pacific/Guam", client_action_key: punch.client_action_key
        )
        row
      end

      # 2h30m in South (out of scope for Manager North), a 15-minute gap, then 2h30m in North.
      make_shift.call("2026-12-04 08:00:00 +10:00", "2026-12-04 10:30:00 +10:00", ctx[:south_group_id], "s1")
      north_shift = make_shift.call("2026-12-04 10:45:00 +10:00", "2026-12-04 13:15:00 +10:00", ctx[:north_group_id], "n1")
    end

    get "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift.id}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok), response.body
    detail = response.parsed_body["shift"]
    expect(detail["has_exceptions"]).to be(true)
    expect(detail["policy_summary"]).to include(
      "minor_rule_applies" => true, "minor_break_required" => true, "minor_break_missing" => true,
      "minor_longest_continuous_work_seconds" => 9_000,
      "visibility_scope" => "review_group_scoped", "includes_out_of_scope_shifts" => true
    )
    expect(response.body).not_to include("18900")

    # Manager South also reviews North, so it sees both shifts and the full span.
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{ctx[:north_group_id]}/reviewers",
      params: { user_id: manager_south.id }.to_json, headers: staff_headers(org_admin)
    expect(response).to have_http_status(:created), response.body
    get "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift.id}", headers: staff_headers(manager_south)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("shift", "policy_summary")).to include(
      "minor_break_missing" => true, "minor_longest_continuous_work_seconds" => 18_900
    )
  end

  it "enforces effective-interval attestation context, versioned split-shift re-attestation, cross-date unpaid break guards, neighbor-OT concurrency tokens, and fractional duration bounds" do
    # Pin deterministic Guam date (Dec 7, in week starting Sun Dec 6) so shift_a + neighbor
    # reliably contribute to the 2026-12-06 workweek alongside the Dec 12 overnight shift.
    ctx = setup_groups_and_shifts!(shift_date: "2026-12-07")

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
    travel_to Time.zone.parse("2026-12-22 12:00:00 +10:00") do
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
    end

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
    shift_a_token_after_neighbor = fetch_shift_revision_token(ctx[:shift_a_id], manager_north)
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "waiver-blocked-by-corrected-neighbor",
        exception_type: "meal_waiver",
        work_date: shift_date_str,
        reason: "Trying waiver after neighbor moved into shift date",
        evidence_summary: "Ref",
        expected_revision_token: shift_a_token_after_neighbor
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("meal_waiver_ineligible_duration")

    # 2. Versioned split-shift re-attestation after material pair correction while retaining old evidence
    # Move neighbor to shift_date 22:30-23:30 so (shift_a 08:00-13:30, neighbor 22:30-23:30) forms 15.5h split pair!
    travel_to Time.zone.parse("2026-12-22 12:00:00 +10:00") do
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
    end

    # Attest split-shift pair v1 (08:00-23:30)
    shift_a_token_v1 = fetch_shift_revision_token(ctx[:shift_a_id], manager_north)
    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "split-v1-attest",
        exception_type: "split_shift_emergency",
        related_shift_id: neighbor_id,
        reason: "Emergency v1",
        evidence_summary: "Incident #V1",
        expected_revision_token: shift_a_token_v1
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)

    # Duplicate attestation on SAME interval revision (even from reverse direction) -> 409 exception_already_recorded!
    neighbor_token_v1 = fetch_shift_revision_token(neighbor_id, manager_north)
    post "/api/v1/admin/timekeeping_reviews/shifts/#{neighbor_id}/exceptions/attest",
      params: {
        action_key: "split-v1-dup-reverse",
        exception_type: "split_shift_emergency",
        related_shift_id: ctx[:shift_a_id],
        reason: "Duplicate on same interval",
        evidence_summary: "Incident #V1-DUP",
        expected_revision_token: neighbor_token_v1
      }.to_json,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("exception_already_recorded")

    # Materially correct neighbor clock-out to 23:45 (new 15h45m interval!)
    travel_to Time.zone.parse("2026-12-22 12:00:00 +10:00") do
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
    end

    # Old v1 attestation no longer approves the new 15h45m pair; re-attestation SUCCEEDS while retaining v1 row!
    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}", headers: staff_headers(manager_north)
    expect(response.parsed_body.dig("shift", "policy_summary", "split_shift_emergency_approved")).to be(false)
    shift_a_token_v2 = response.parsed_body.dig("shift", "source_revision", "revision_token")

    post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/exceptions/attest",
      params: {
        action_key: "split-v2-attest",
        exception_type: "split_shift_emergency",
        related_shift_id: neighbor_id,
        reason: "Re-attested extended emergency v2",
        evidence_summary: "Incident #V2",
        expected_revision_token: shift_a_token_v2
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
    travel_to Time.zone.parse("2026-12-22 12:00:00 +10:00") do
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
    end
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

    travel_to Time.zone.parse("2026-12-22 12:00:00 +10:00") do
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
    end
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

    travel_to Time.zone.parse("2026-12-22 12:00:00 +10:00") do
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
    end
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

  it "paginates >100 authorized shifts with opaque cursors, handles tie times, unauthorized non-starvation, sparse filtered pages, bounded context, and invalid cursors" do
    ctx = setup_groups_and_shifts!

    authorized_ids = []
    unauthorized_ids = []
    tie_at = Time.zone.parse("2026-06-30 08:00:00 +10:00").utc
    oldest_auth_id = nil
    corrected_into_week_anchor_id = nil

    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      north_group = TimekeepingReviewGroup.find(ctx[:north_group_id])
      south_group = TimekeepingReviewGroup.find(ctx[:south_group_id])
      earliest_assign_at = Time.zone.parse("2026-04-01 00:00:00 +10:00").utc

      pag_emp_a = create(:employee, company: company, department: nil, first_name: "PagNorth", last_name: "Worker")
      pag_emp_b = create(:employee, company: company, department: nil, first_name: "PagSouth", last_name: "Worker")
      subject_a = TimekeepingClockSubject.create!(company: company, employee: pag_emp_a, subject_kind: "employee")
      subject_b = TimekeepingClockSubject.create!(company: company, employee: pag_emp_b, subject_kind: "employee")
      TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: subject_a, employee: pag_emp_a,
        review_group: north_group, version: 1, status: "active",
        assigned_by_user: org_admin, assigned_at: earliest_assign_at
      )
      TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: subject_b, employee: pag_emp_b,
        review_group: south_group, version: 1, status: "active",
        assigned_by_user: org_admin, assigned_at: earliest_assign_at
      )

      # Create 105 newer unauthorized shifts in South (pag_emp_b) so >100 unauthorized never starve North!
      base_unauth = Time.zone.parse("2026-11-01 08:00:00 +10:00").utc
      105.times do |i|
        s_in = base_unauth + (i * 4).hours
        s_out = s_in + 2.hours
        d_in = PayrollBusinessClock.date_for(s_in)
        d_out = PayrollBusinessClock.date_for(s_out)
        s = TimekeepingShift.create!(
          company: company, clock_subject: subject_b, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: s_in, clocked_out_at: s_out,
          clock_in_work_date: d_in, clock_out_work_date: d_out,
          workweek_started_on: d_in - d_in.wday.days, timezone: "Pacific/Guam",
          worked_seconds: 7200
        )
        unauthorized_ids << s.id.to_s
      end

      # Create 105 authorized shifts in North with tie timestamps spanning the 100-row boundary:
      # 2 oldest shifts on 2026-06-01 / 2026-06-02 (6h -> meal_required => has_exceptions: true)
      2.times do |i|
        d = Date.new(2026, 6, 1) + i.days
        s_in = Time.zone.parse("#{d.iso8601} 08:00:00 +10:00").utc
        s_out = s_in + 6.hours
        s = TimekeepingShift.create!(
          company: company, clock_subject: subject_a, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: s_in, clocked_out_at: s_out,
          clock_in_work_date: d, clock_out_work_date: d,
          workweek_started_on: d - d.wday.days, timezone: "Pacific/Guam",
          worked_seconds: 21_600
        )
        authorized_ids << s.id.to_s
        oldest_auth_id ||= s.id.to_s
      end

      # 3 shifts on the exact same tie timestamp (2026-06-30 08:00) across 3 North subjects
      3.times do |i|
        tie_emp = create(:employee, company: company, department: nil, first_name: "Tie#{i}", last_name: "Worker")
        tie_subj = TimekeepingClockSubject.create!(company: company, employee: tie_emp, subject_kind: "employee")
        TimekeepingWorkerAssignment.create!(
          company: company, clock_subject: tie_subj, employee: tie_emp,
          review_group: north_group, version: 1, status: "active",
          assigned_by_user: org_admin, assigned_at: earliest_assign_at
        )
        s = TimekeepingShift.create!(
          company: company, clock_subject: tie_subj, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: tie_at, clocked_out_at: tie_at + 2.hours,
          clock_in_work_date: Date.new(2026, 6, 30), clock_out_work_date: Date.new(2026, 6, 30),
          workweek_started_on: Date.new(2026, 6, 28), timezone: "Pacific/Guam",
          worked_seconds: 7200
        )
        authorized_ids << s.id.to_s
      end

      # 99 newer short 2h shifts (1 per day, 2026-07-01..2026-10-07) so ZERO meal/split/OT exceptions!
      99.times do |i|
        d = Date.new(2026, 7, 1) + i.days
        s_in = Time.zone.parse("#{d.iso8601} 08:00:00 +10:00").utc
        s_out = s_in + 2.hours
        s = TimekeepingShift.create!(
          company: company, clock_subject: subject_a, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: s_in, clocked_out_at: s_out,
          clock_in_work_date: d, clock_out_work_date: d,
          workweek_started_on: d - d.wday.days, timezone: "Pacific/Guam",
          worked_seconds: 7200
        )
        authorized_ids << s.id.to_s
        corrected_into_week_anchor_id = s.id.to_s if i == 98
      end

      # Create an unrelated-month shift (2026-05-10) corrected INTO the anchor shift's workday/workweek!
      anchor = TimekeepingShift.find(corrected_into_week_anchor_id)
      moved_shift = TimekeepingShift.create!(
        company: company, clock_subject: subject_a, module_switch: activation,
        status: "completed", entry_source: "manual_recovery",
        clocked_in_at: Time.zone.parse("2026-05-10 08:00:00 +10:00").utc,
        clocked_out_at: Time.zone.parse("2026-05-10 10:00:00 +10:00").utc,
        clock_in_work_date: Date.new(2026, 5, 10), clock_out_work_date: Date.new(2026, 5, 10),
        workweek_started_on: Date.new(2026, 5, 10), timezone: "Pacific/Guam",
        worked_seconds: 7200
      )
      moved_in = anchor.clocked_out_at + 1.hour
      moved_out = moved_in + 1.hour
      moved_date = PayrollBusinessClock.date_for(moved_in)
      TimekeepingShiftCorrection.create!(
        company: company, clock_subject: subject_a, employee: pag_emp_a,
        shift: moved_shift, module_switch: activation, review_group: north_group,
        actor_user: manager_north, revision_number: 1,
        corrected_clocked_in_at: moved_in, corrected_clocked_out_at: moved_out,
        corrected_clock_in_work_date: moved_date, corrected_clock_out_work_date: moved_date,
        corrected_workweek_started_on: moved_date - moved_date.wday.days,
        timezone: "Pacific/Guam",
        corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0,
        corrected_worked_seconds: 3600,
        reason: "Corrected into anchor week", action_key: "moved-into-anchor-week",
        request_fingerprint: "c" * 64, recorded_at: Time.current
      )
      authorized_ids << moved_shift.id.to_s
      expect(south_group).to be_present
    end

    # 1. Full pagination across >100 authorized shifts (with >100 unauthorized never starving)
    get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    page1 = response.parsed_body
    expect(page1["shifts"].length).to eq(100)
    expect(page1.dig("summary", "total_shifts")).to eq(100)
    next_cursor = page1.dig("pagination", "next_cursor")
    expect(next_cursor).to be_a(String).and be_present

    page1_ids = page1["shifts"].map { |s| s["id"] }
    expect(page1_ids & unauthorized_ids).to be_empty

    # Verify bounded policy context included the 2026-06-10 shift corrected INTO the anchor's workday/workweek
    anchor_row = page1["shifts"].find { |s| s["id"] == corrected_into_week_anchor_id }
    expect(anchor_row).to be_present
    expect(anchor_row.dig("policy_summary", "workday_worked_seconds")).to be >= (7200 + 3600)

    get "/api/v1/admin/timekeeping_reviews", params: { cursor: next_cursor }, headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    page2 = response.parsed_body
    page2_ids = page2["shifts"].map { |s| s["id"] }
    expect(page2_ids).not_to be_empty
    expect(page1_ids & page2_ids).to be_empty # zero overlap across tie-timestamp boundary!
    expect(page2_ids).to include(oldest_auth_id)
    expect(page2.dig("pagination", "next_cursor")).to be_nil

    # 2. Sparse / empty scanned page with selective filter (exceptions_only=true) + continuation!
    # Approve/clear setup shift_a's exception? Better: filter by work_date_to=2026-11-18 so setup shift_a (today) is excluded;
    # the newest 100 authorized candidates are 2h shifts (0 exceptions), and the oldest 2 (2026-08-01/02) have meal_required exceptions!
    get "/api/v1/admin/timekeeping_reviews",
      params: { exceptions_only: "true", work_date_to: "2026-11-18" },
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    sparse_p1 = response.parsed_body
    expect(sparse_p1["shifts"]).to eq([])
    # The counts still cover the whole scanned page, not just the shifts the filter left (row 65).
    expect(sparse_p1["summary"]).to include("total_shifts" => 100, "exceptions_count" => 0)
    sparse_cursor = sparse_p1.dig("pagination", "next_cursor")
    expect(sparse_cursor).to be_a(String).and be_present

    get "/api/v1/admin/timekeeping_reviews",
      params: { exceptions_only: "true", work_date_to: "2026-11-18", cursor: sparse_cursor },
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    sparse_p2 = response.parsed_body
    expect(sparse_p2["shifts"].map { |s| s["id"] }).to include(oldest_auth_id)
    expect(sparse_p2.dig("pagination", "next_cursor")).to be_nil

    # 3. Malformed / tampered cursors -> 422 invalid_cursor
    [
      "not!valid!base64",
      Base64.urlsafe_encode64("not-json", padding: false),
      Base64.urlsafe_encode64(JSON.generate("v" => 2, "clocked_in_at" => "2026-10-15T00:00:00Z", "id" => 1), padding: false),
      Base64.urlsafe_encode64(JSON.generate("v" => 1, "clocked_in_at" => "not-a-date", "id" => 1), padding: false),
      Base64.urlsafe_encode64(JSON.generate("v" => 1, "clocked_in_at" => "2026-10-15T00:00:00Z", "id" => -5), padding: false),
      Base64.urlsafe_encode64(JSON.generate("v" => 1, "clocked_in_at" => "2026-10-15T00:00:00Z", "id" => 1, "extra" => true), padding: false)
    ].each do |bad_cursor|
      get "/api/v1/admin/timekeeping_reviews", params: { cursor: bad_cursor }, headers: staff_headers(manager_north)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_cursor")
    end

    # 4. Valid-format cursor built from an unauthorized shift NEVER authorizes unauthorized shifts
    unauth_cursor = Base64.urlsafe_encode64(
      JSON.generate("v" => 1, "clocked_in_at" => "2026-12-31T00:00:00.000000Z", "id" => unauthorized_ids.last.to_i),
      padding: false
    )
    get "/api/v1/admin/timekeeping_reviews", params: { cursor: unauth_cursor }, headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["shifts"].map { |s| s["id"] } & unauthorized_ids).to be_empty
  end

  it "names the overlapping shift by the start time it counts with now, with the date when it is another day" do
    ctx = setup_groups_and_shifts!(shift_date: "2026-12-07")
    evening_id = nil
    travel_to Time.zone.parse("2026-12-09 09:00:00 +10:00") do
      TenantScope.with_company(company.id) do
        evening = TimekeepingShift.create!(
          company: company, clock_subject: TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id),
          module_switch: CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY),
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: Time.zone.parse("2026-12-07 19:22:00 +10:00").utc, clocked_out_at: Time.zone.parse("2026-12-07 23:30:00 +10:00").utc,
          clock_in_work_date: Date.new(2026, 12, 7), clock_out_work_date: Date.new(2026, 12, 7),
          workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam", worked_seconds: 14_880
        )
        evening_id = evening.id.to_s
      end

      correct = lambda do |shift_id, key, from, to, revision: 0|
        post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections",
          params: {
            action_key: key, corrected_clocked_in_at: from, corrected_clocked_out_at: to, reason: "Overlap wording",
            expected_correction_revision: revision, expected_decision_number: 0,
            expected_revision_token: fetch_shift_revision_token(shift_id, manager_north)
          }.to_json,
          headers: staff_headers(manager_north)
      end
      refused = lambda do |message|
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to eq("code" => "overlapping_shift", "error" => message, "conflicting_shift_id" => evening_id)
      end

      # Same day, as first recorded.
      correct.call(ctx[:shift_a_id], "name-raw", "2026-12-07T08:00:00+10:00", "2026-12-07T20:00:00+10:00")
      refused.call("This overlaps their 7:22 PM shift.")

      # A reviewer moves the evening shift: its corrected start is the one named.
      correct.call(evening_id, "move-evening", "2026-12-07T19:15:00+10:00", "2026-12-07T23:30:00+10:00")
      expect(response).to have_http_status(:created)
      correct.call(ctx[:shift_a_id], "name-corrected", "2026-12-07T08:00:00+10:00", "2026-12-07T19:20:00+10:00")
      refused.call("This overlaps their 7:15 PM shift.")

      # Moved to the next day by a correction, and reached from an overnight edit: the date is named too.
      correct.call(evening_id, "move-evening-next-day", "2026-12-08T01:05:00+10:00", "2026-12-08T05:00:00+10:00", revision: 1)
      expect(response).to have_http_status(:created)
      correct.call(ctx[:shift_a_id], "name-other-day", "2026-12-07T18:00:00+10:00", "2026-12-08T02:00:00+10:00")
      refused.call("This overlaps their Dec 8, 1:05 AM shift.")
    end
  end

  it "prevents completed-shift corrections from overlapping an active shift while allowing exact past touching and clean phone clock-out" do
    ctx = setup_groups_and_shifts!(shift_date: "2026-12-07")
    past_shift_id = nil
    active_shift_id = nil

    travel_to Time.zone.parse("2026-12-08 09:00:00 +10:00") do
      TenantScope.with_company(company.id) do
        activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        subject_a = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
        past = TimekeepingShift.create!(
          company: company, clock_subject: subject_a, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: Time.zone.parse("2026-12-08 06:00:00 +10:00").utc,
          clocked_out_at: Time.zone.parse("2026-12-08 08:00:00 +10:00").utc,
          clock_in_work_date: Date.new(2026, 12, 8), clock_out_work_date: Date.new(2026, 12, 8),
          workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
          worked_seconds: 7200
        )
        past_shift_id = past.id.to_s
      end

      # Worker clocks in at 09:00 ChST (active shift)
      post "/api/v1/employee/clock/in",
        params: { action_key: "active-open-in", site_id: ctx[:site_id], work_category_id: ctx[:category_id] }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:created)
      active_shift_id = response.parsed_body.dig("shift", "id")
    end

    # At 10:00 ChST: active shift started at 09:00 and is still open.
    travel_to Time.zone.parse("2026-12-08 10:00:00 +10:00") do
      get "/api/v1/admin/timekeeping_reviews/shifts/#{past_shift_id}", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      token = response.parsed_body.dig("shift", "source_revision", "revision_token")

      # Attempted correction 11:00-12:00 (after now=10:00) -> rejected as 422 future_correction_time!
      post "/api/v1/admin/timekeeping_reviews/shifts/#{past_shift_id}/corrections",
        params: {
          action_key: "overlap-open-future-11-12",
          corrected_clocked_in_at: "2026-12-08T11:00:00+10:00",
          corrected_clocked_out_at: "2026-12-08T12:00:00+10:00",
          reason: "Invalid future correction interval",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: token
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("future_correction_time")

      # Attempted correction 09:15-09:45 (not in the future, inside unbounded active shift [09:00, +inf)) -> 409 overlapping_shift!
      post "/api/v1/admin/timekeeping_reviews/shifts/#{past_shift_id}/corrections",
        params: {
          action_key: "overlap-open-inside-0915-0945",
          corrected_clocked_in_at: "2026-12-08T09:15:00+10:00",
          corrected_clocked_out_at: "2026-12-08T09:45:00+10:00",
          reason: "Overlaps inside unbounded active shift",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: token
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("overlapping_shift")
      expect(response.parsed_body["conflicting_shift_id"]).to eq(active_shift_id)
      expect(response.parsed_body["error"]).to eq("This overlaps their active 9:00 AM shift.")

      # Attempted correction 08:00-09:30 -> 409 overlapping_shift!
      post "/api/v1/admin/timekeeping_reviews/shifts/#{past_shift_id}/corrections",
        params: {
          action_key: "overlap-open-partial",
          corrected_clocked_in_at: "2026-12-08T08:00:00+10:00",
          corrected_clocked_out_at: "2026-12-08T09:30:00+10:00",
          reason: "Overlaps open start",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: token
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("overlapping_shift")

      # Exact past touching 06:00-09:00 -> ACCEPTED 201!
      post "/api/v1/admin/timekeeping_reviews/shifts/#{past_shift_id}/corrections",
        params: {
          action_key: "adjacent-past-06-09",
          corrected_clocked_in_at: "2026-12-08T06:00:00+10:00",
          corrected_clocked_out_at: "2026-12-08T09:00:00+10:00",
          reason: "Worked right up to 09:00 before next shift",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: token
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:created)
    end

    # At 13:00 ChST: worker clocks out of active shift (09:00-13:00) cleanly with zero overlap!
    travel_to Time.zone.parse("2026-12-08 13:00:00 +10:00") do
      post "/api/v1/employee/clock/out",
        params: { action_key: "active-open-out", shift_id: active_shift_id }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("shift", "status")).to eq("completed")
    end
  end

  it "sets attested exception status from full policy results even when worker consent is on an inaccessible peer shift" do
    ctx = setup_groups_and_shifts!
    north_shift_id = nil
    south_shift_id = nil

    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      cross_emp = create(:employee, company: company, department: nil, first_name: "Cora", last_name: "Consent")
      cross_worker = create(:user, role: :portal_employee, organization: organization, company: company, name: "Cora Worker", email: "maya.cross@demo-clock.example", clerk_id: "user_rev_cora")
      cross_link = EmployeeAccountLink.create!(company: company, employee: cross_emp, user: cross_worker)
      subject = TimekeepingClockSubject.create!(company: company, employee: cross_emp, subject_kind: "employee")
      site = TimekeepingSite.find(ctx[:site_id])
      cat = TimekeepingWorkCategory.find(ctx[:category_id])
      assignment = TimekeepingWorkerAssignment.create!(
        company: company, clock_subject: subject, employee: cross_emp,
        review_group_id: ctx[:north_group_id], version: 1, status: "active",
        assigned_by_user: org_admin, assigned_at: Time.zone.parse("2026-12-01 00:00:00 +10:00").utc
      )
      TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: site, is_primary: true)
      TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: cat)

      make_shift = lambda do |in_str, out_str, group_id, suffix|
        s_in = Time.zone.parse(in_str).utc
        s_out = Time.zone.parse(out_str).utc
        d = Date.new(2026, 12, 11)
        s = TimekeepingShift.create!(
          company: company, clock_subject: subject, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: s_in, clocked_out_at: s_out,
          clock_in_work_date: d, clock_out_work_date: d,
          workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
          worked_seconds: TimekeepingShift.rounded_interval_seconds(s_in, s_out)
        )
        p = TimekeepingPunch.create!(
          company: company, clock_subject: subject, employee: cross_emp, shift: s,
          module_switch: activation, actor_user: cross_worker, employee_account_link: cross_link,
          punch_type: "clock_in", capture_channel: "phone", occurred_at: s_in,
          work_date: d, workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
          client_action_key: "wcr-consent-#{suffix}"
        )
        TimekeepingWorkChoiceRecord.create!(
          company: company, clock_subject: subject, employee: cross_emp, shift: s,
          punch: p, punch_type: "clock_in",
          module_switch: activation, worker_assignment: assignment, assignment_version: assignment.version,
          site: site, work_category: cat, review_group_id: group_id,
          capture_channel: "phone", actor_user: cross_worker, employee_account_link: cross_link,
          site_name_snapshot: site.name, work_category_name_snapshot: cat.name,
          recorded_at: s_in, work_date: d, timezone: "Pacific/Guam",
          client_action_key: p.client_action_key
        )
        s
      end

      # 3h in North + 2.5h in South = 5.5h total (>5h meal required, <=6h waiver eligible!)
      north_s = make_shift.call("2026-12-11 08:00:00 +10:00", "2026-12-11 11:00:00 +10:00", ctx[:north_group_id], "n")
      south_s = make_shift.call("2026-12-11 12:00:00 +10:00", "2026-12-11 14:30:00 +10:00", ctx[:south_group_id], "s")
      north_shift_id = north_s.id.to_s
      south_shift_id = south_s.id.to_s

      # Worker consent recorded ONLY on the South shift (inaccessible to manager_north!)
      TimekeepingShiftException.create!(
        company: company, clock_subject: subject, employee: cross_emp, shift: south_s,
        module_switch: activation, actor_user: cross_worker, employee_account_link: cross_link,
        exception_type: "meal_waiver", authority_kind: "worker_report", capture_channel: "phone",
        work_date: Date.new(2026, 12, 11), workweek_started_on: Date.new(2026, 12, 6),
        timezone: "Pacific/Guam", worker_consented: true, employer_consented: false,
        extraordinary_emergency: false, reason: "Worker consented on South shift",
        evidence_summary: "Phone consent", client_action_key: "worker-consent-south-only",
        recorded_at: Time.zone.parse("2026-12-11 14:35:00 +10:00").utc,
        metadata: { "workday_worked_seconds_at_capture" => 19_800 }
      )
    end

    # Manager North attests meal_waiver on North shift:
    # Full policy evaluation sees South consent -> meal_waiver_effective == true AND exception.authorization_status == "effective"!
    north_token = fetch_shift_revision_token(north_shift_id, manager_north)
    attest_params = {
      action_key: "attest-cross-consent-1",
      exception_type: "meal_waiver",
      work_date: "2026-12-11",
      reason: "Mutual waiver approved for 5.5h day",
      evidence_summary: "Signed waiver form",
      expected_revision_token: north_token
    }.to_json

    post "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}/exceptions/attest",
      params: attest_params,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    body = response.parsed_body
    expect(body.dig("shift", "policy_summary", "meal_waiver_effective")).to be(true)
    expect(body.dig("exception", "authorization_status")).to eq("effective")
    expect(body.dig("exception", "effective_eligible")).to be(true)
    expect(body.dig("shift", "exceptions").map { |e| e["shift_id"] }).to eq([ north_shift_id ])
    expect(body.dig("shift", "exceptions", 0, "authorization_status")).to eq("effective")
    expect(body.dig("shift", "exceptions", 0, "effective_eligible")).to be(true)
    expect(body.dig("shift", "policy_summary")).not_to have_key("workday_worked_seconds")
    expect(body.dig("exception", "metadata")).not_to have_key("workday_worked_seconds_at_capture")
    expect(body.dig("exception", "shift_id")).to eq(north_shift_id)
    expect(body.dig("exception", "related_shift_id")).to be_nil

    # Exact idempotent retry returns the same effective status, filtered exceptions, and sanitized aggregates
    post "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}/exceptions/attest",
      params: attest_params,
      headers: staff_headers(manager_north)
    expect(response).to have_http_status(:created)
    expect(response.headers["X-Idempotent-Replay"]).to eq("true")
    replay = response.parsed_body
    expect(replay.dig("exception", "authorization_status")).to eq("effective")
    expect(replay.dig("exception", "effective_eligible")).to be(true)
    expect(replay.dig("shift", "exceptions").map { |e| e["shift_id"] }).to eq([ north_shift_id ])
    expect(replay.dig("shift", "policy_summary")).not_to have_key("workday_worked_seconds")
    expect(replay.dig("exception", "shift_id")).to eq(north_shift_id)
    expect(replay.dig("exception", "related_shift_id")).to be_nil
  end

  it "accepts a reasoned zero-unpaid same-workday correction with consistent compensable time and meal summary while keeping original break evidence visible" do
    ctx = setup_groups_and_shifts!
    meal_shift_id = nil
    meal_start = Time.zone.parse("2026-12-10 11:00:00 +10:00").utc
    meal_end = Time.zone.parse("2026-12-10 11:30:00 +10:00").utc

    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject_a = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
      s = TimekeepingShift.create!(
        company: company, clock_subject: subject_a, module_switch: activation,
        status: "completed", entry_source: "manual_recovery",
        clocked_in_at: Time.zone.parse("2026-12-10 08:00:00 +10:00").utc,
        clocked_out_at: Time.zone.parse("2026-12-10 14:00:00 +10:00").utc,
        clock_in_work_date: Date.new(2026, 12, 10), clock_out_work_date: Date.new(2026, 12, 10),
        workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
        worked_seconds: 19_800, paid_break_seconds: 0, unpaid_break_seconds: 1800
      )
      TimekeepingBreak.create!(
        company: company, clock_subject: subject_a, employee: employee_a, shift: s,
        module_switch: activation, actor_user: worker_a, employee_account_link: link_a,
        break_type: "unpaid_meal", capture_channel: "manual_recovery", status: "completed",
        started_at: meal_start, ended_at: meal_end,
        start_work_date: Date.new(2026, 12, 10), end_work_date: Date.new(2026, 12, 10),
        workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
        duration_seconds: 1800, fully_relieved: true, qualifying_unpaid_meal: true, paid: false,
        start_action_key: "zero-unpaid-meal-s", end_action_key: "zero-unpaid-meal-e"
      )
      meal_shift_id = s.id.to_s
    end

    get "/api/v1/admin/timekeeping_reviews/shifts/#{meal_shift_id}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    before_shift = response.parsed_body["shift"]
    expect(before_shift.dig("policy_summary", "qualifying_unpaid_meal_taken")).to be(true)
    token = before_shift.dig("source_revision", "revision_token")

    # Manager restores the interrupted 30m meal as compensable time (corrected_unpaid_break_seconds: 0)
    travel_to Time.zone.parse("2026-12-11 12:00:00 +10:00") do
      post "/api/v1/admin/timekeeping_reviews/shifts/#{meal_shift_id}/corrections",
        params: {
          action_key: "restore-interrupted-meal-paid",
          corrected_clocked_in_at: "2026-12-10T08:00:00+10:00",
          corrected_clocked_out_at: "2026-12-10T14:00:00+10:00",
          corrected_paid_break_seconds: 0,
          corrected_unpaid_break_seconds: 0,
          reason: "Meal interrupted by urgent dispatch; restoring 30m as compensable time",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: token
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:created)
    end

    after_shift = response.parsed_body["shift"]
    # Both compensable time and meal policy agree: 30m is compensable (21_600s) and NOT counted as an unpaid meal
    expect(after_shift.dig("effective", "worked_seconds")).to eq(21_600)
    expect(after_shift.dig("compensable_time", "known_compensable_worked_seconds")).to eq(21_600)
    expect(after_shift.dig("policy_summary", "workday_worked_seconds")).to eq(21_600)
    expect(after_shift.dig("policy_summary", "qualifying_unpaid_meal_taken")).to be(false)
    expect(after_shift.dig("policy_summary", "meal_required")).to be(true)
    expect(after_shift["has_exceptions"]).to be(true)

    # Original break timestamps and classifications remain visible
    expect(after_shift["breaks"].length).to eq(1)
    expect(after_shift.dig("breaks", 0, "break_type")).to eq("unpaid_meal")
    expect(after_shift.dig("breaks", 0, "qualifying_unpaid_meal")).to be(true)
    expect(after_shift.dig("breaks", 0, "duration_seconds")).to eq(1800)
    expect(after_shift.dig("breaks", 0, "started_at")).to eq("2026-12-10T11:00:00+10:00")
    expect(after_shift.dig("breaks", 0, "ended_at")).to eq("2026-12-10T11:30:00+10:00")
  end

  it "enforces effective non-overlap across phone clock-in and outage recovery after corrections, preserves raw exclusion, touching/empty boundaries, and rejects future corrected ends" do
    ctx = setup_groups_and_shifts!(shift_date: "2026-12-07")

    # Correct shift_a from raw [08:00, 13:30) to effective [15:00, 17:00) on 2026-12-07
    travel_to Time.zone.parse("2026-12-07 18:00:00 +10:00") do
      token = fetch_shift_revision_token(ctx[:shift_a_id], manager_north)

      # Future corrected end (18:30 > now=18:00) is rejected with 422 future_correction_time even with no active shift
      post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
        params: {
          action_key: "future-end-rejected",
          corrected_clocked_in_at: "2026-12-07T15:00:00+10:00",
          corrected_clocked_out_at: "2026-12-07T18:30:00+10:00",
          reason: "Future end attempt",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: token
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("future_correction_time")

      post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
        params: {
          action_key: "move-a-to-15-17",
          corrected_clocked_in_at: "2026-12-07T15:00:00+10:00",
          corrected_clocked_out_at: "2026-12-07T17:00:00+10:00",
          reason: "Shift actually occurred 15:00-17:00",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: token
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:created)

      # Historical outage recovery overlapping ONLY corrected interval [15:00, 17:00) -> 409 overlapping_shift (recorded refusal)
      post "/api/v1/employee/clock/recoveries",
        params: {
          action_key: "outage-hits-corrected-only",
          recovery_kind: "outage_shift",
          recovery_source: "outage",
          reason: "Overlaps corrected interval only",
          clocked_in_at: "2026-12-07T15:30:00+10:00",
          clocked_out_at: "2026-12-07T16:30:00+10:00"
        }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("overlapping_shift")

      # Historical outage recovery overlapping ONLY raw interval [08:00, 13:30) -> 409 overlapping_shift (raw evidence survives!)
      post "/api/v1/employee/clock/recoveries",
        params: {
          action_key: "outage-hits-raw-only",
          recovery_kind: "outage_shift",
          recovery_source: "outage",
          reason: "Overlaps raw interval only",
          clocked_in_at: "2026-12-07T09:00:00+10:00",
          clocked_out_at: "2026-12-07T10:00:00+10:00"
        }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("overlapping_shift")

      # Exact touching boundary [17:00, 17:30) succeeds (half-open '[)' semantics)
      post "/api/v1/employee/clock/recoveries",
        params: {
          action_key: "outage-touching-17-1730",
          recovery_kind: "outage_shift",
          recovery_source: "outage",
          reason: "Touching corrected end boundary",
          clocked_in_at: "2026-12-07T17:00:00+10:00",
          clocked_out_at: "2026-12-07T17:30:00+10:00"
        }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:created)

      # Empty 0-second shift at 14:00 does NOT block [13:30, 15:00)
      TenantScope.with_company(company.id) do
        activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        subject_a = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
        empty_t = Time.zone.parse("2026-12-07 14:00:00 +10:00").utc
        TimekeepingShift.create!(
          company: company, clock_subject: subject_a, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: empty_t, clocked_out_at: empty_t,
          clock_in_work_date: Date.new(2026, 12, 7), clock_out_work_date: Date.new(2026, 12, 7),
          workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam", worked_seconds: 0
        )
      end
      post "/api/v1/employee/clock/recoveries",
        params: {
          action_key: "outage-spans-empty-shift",
          recovery_kind: "outage_shift",
          recovery_source: "outage",
          reason: "Spans empty 0s shift between raw and corrected",
          clocked_in_at: "2026-12-07T13:30:00+10:00",
          clocked_out_at: "2026-12-07T15:00:00+10:00"
        }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:created)
    end

    # Live phone clock-in at 16:00 (inside corrected [15:00, 17:00), outside raw [08:00, 13:30)) -> 409 overlapping_shift!
    travel_to Time.zone.parse("2026-12-07 16:00:00 +10:00") do
      post "/api/v1/employee/clock/in",
        params: { action_key: "phone-in-hits-corrected", site_id: ctx[:site_id], work_category_id: ctx[:category_id] }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("overlapping_shift")
    end
  end

  it "retains enduring dated meal waiver evidence across queue, detail, tokens, and locked attestation when peer shift is corrected beyond 14 days away without disclosing out-of-group IDs" do
    ctx = setup_groups_and_shifts!(shift_date: "2026-12-07")
    north_shift_id = nil
    south_peer_id = nil

    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject_a = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
      site = TimekeepingSite.find(ctx[:site_id])
      cat = TimekeepingWorkCategory.find(ctx[:category_id])
      assignment = TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: subject_a.id).last!

      # Dec 11: North shift (08:00-13:30 = 5.5h) and South peer shift (14:00-14:30 = 0.5h) with worker meal_waiver for 2026-12-11
      [
        [ "2026-12-11 08:00:00 +10:00", "2026-12-11 13:30:00 +10:00", ctx[:north_group_id], "far-n" ],
        [ "2026-12-11 14:00:00 +10:00", "2026-12-11 14:30:00 +10:00", ctx[:south_group_id], "far-s" ]
      ].each do |i_s, o_s, gid, suf|
        s_in = Time.zone.parse(i_s).utc
        s_out = Time.zone.parse(o_s).utc
        s = TimekeepingShift.create!(
          company: company, clock_subject: subject_a, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: s_in, clocked_out_at: s_out,
          clock_in_work_date: Date.new(2026, 12, 11), clock_out_work_date: Date.new(2026, 12, 11),
          workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
          worked_seconds: TimekeepingShift.rounded_interval_seconds(s_in, s_out)
        )
        p_in = TimekeepingPunch.create!(
          company: company, clock_subject: subject_a, employee: employee_a, shift: s,
          module_switch: activation, actor_user: worker_a, employee_account_link: link_a,
          punch_type: "clock_in", capture_channel: "phone", occurred_at: s_in,
          work_date: Date.new(2026, 12, 11), workweek_started_on: Date.new(2026, 12, 6),
          timezone: "Pacific/Guam", client_action_key: "wcr-#{suf}"
        )
        TimekeepingWorkChoiceRecord.create!(
          company: company, clock_subject: subject_a, employee: employee_a, shift: s,
          punch: p_in, punch_type: "clock_in",
          module_switch: activation, worker_assignment: assignment, assignment_version: assignment.version,
          site: site, work_category: cat, review_group_id: gid,
          capture_channel: "phone", actor_user: worker_a, employee_account_link: link_a,
          site_name_snapshot: site.name, work_category_name_snapshot: cat.name,
          recorded_at: s_in, work_date: Date.new(2026, 12, 11),
          timezone: "Pacific/Guam", client_action_key: p_in.client_action_key
        )
        north_shift_id = s.id.to_s if suf == "far-n"
        south_peer_id = s.id.to_s if suf == "far-s"
      end

      TimekeepingShiftException.create!(
        company: company, clock_subject: subject_a, employee: employee_a,
        shift_id: south_peer_id, module_switch: activation,
        actor_user: worker_a, employee_account_link: link_a,
        exception_type: "meal_waiver", authority_kind: "worker_report",
        capture_channel: "phone", work_date: Date.new(2026, 12, 11),
        workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
        worker_consented: true, employer_consented: false, extraordinary_emergency: false,
        reason: "Enduring Dec 11 worker consent", evidence_summary: "Signed Dec 11",
        client_action_key: "far-peer-dec11-waiver",
        recorded_at: Time.zone.parse("2026-12-11 14:35:00 +10:00").utc
      )
    end

    # Manager South corrects South peer shift 30 days away (2026-11-11, well beyond 14-day bounded window!)
    travel_to Time.zone.parse("2026-12-12 12:00:00 +10:00") do
      south_token = fetch_shift_revision_token(south_peer_id, manager_south)
      post "/api/v1/admin/timekeeping_reviews/shifts/#{south_peer_id}/corrections",
        params: {
          action_key: "move-south-peer-30d-away",
          corrected_clocked_in_at: "2026-11-11T14:00:00+10:00",
          corrected_clocked_out_at: "2026-11-11T14:30:00+10:00",
          reason: "Peer shift actually occurred a month earlier",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: south_token
        }.to_json,
        headers: staff_headers(manager_south)
      expect(response).to have_http_status(:created)

      # Queue and detail for North shift BOTH retain the enduring Dec 11 worker consent without disclosing south_peer_id
      get "/api/v1/admin/timekeeping_reviews?work_date_from=2026-12-11&work_date_to=2026-12-11", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      queue_row = response.parsed_body["shifts"].find { |s| s["id"] == north_shift_id }
      expect(queue_row).to be_present
      expect(queue_row.dig("policy_summary", "workday_meal_waivers", "2026-12-11", "worker_reported")).to be(true)
      expect(queue_row.dig("policy_summary", "meal_waiver_pending_employer_attestation")).to be(true)
      expect(queue_row.fetch("exceptions").map { |exception| exception["shift_id"] }).not_to include(south_peer_id)

      get "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      detail_row = response.parsed_body["shift"]
      expect(detail_row.dig("policy_summary", "workday_meal_waivers", "2026-12-11", "worker_reported")).to be(true)
      expect(detail_row.dig("source_revision", "revision_token")).to eq(queue_row.dig("source_revision", "revision_token"))
      expect(detail_row.fetch("exceptions").map { |exception| exception["shift_id"] }).not_to include(south_peer_id)

      # Employer attestation consumes enduring Dec 11 consent -> effective == true, never leaks south_peer_id!
      attest_body = {
        action_key: "attest-far-peer-dec11",
        exception_type: "meal_waiver",
        work_date: "2026-12-11",
        reason: "Confirmed enduring Dec 11 mutual waiver",
        evidence_summary: "Signed Dec 11 form",
        expected_revision_token: detail_row.dig("source_revision", "revision_token")
      }.to_json
      post "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}/exceptions/attest",
        params: attest_body,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("shift", "policy_summary", "meal_waiver_effective")).to be(true)
      expect(response.parsed_body.dig("exception", "authorization_status")).to eq("effective")
      expect(response.parsed_body.dig("shift", "exceptions").map { |exception| exception["shift_id"] })
        .not_to include(south_peer_id)

      post "/api/v1/admin/timekeeping_assignments/review_groups/#{ctx[:south_group_id]}/reviewers",
        params: { user_id: manager_north.id }.to_json,
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:created)

      retained_report = include(
        "shift_id" => south_peer_id,
        "reason" => "Enduring Dec 11 worker consent",
        "evidence_summary" => "Signed Dec 11"
      )
      get "/api/v1/admin/timekeeping_reviews?work_date_from=2026-12-11&work_date_to=2026-12-11",
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      queue_row = response.parsed_body.fetch("shifts").find { |row| row["id"] == north_shift_id }
      expect(queue_row.fetch("exceptions")).to include(retained_report)

      get "/api/v1/admin/timekeeping_reviews/shifts/#{north_shift_id}", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("shift", "exceptions")).to include(retained_report)
    end
  end

  it "conserves cross-date corrected work totals with fractional-second qualifying meals and returns generic actionable errors without disclosing hidden shift IDs or durations" do
    ctx = setup_groups_and_shifts!(shift_date: "2026-12-07")
    frac_shift_id = nil

    TenantScope.with_company(company.id) do
      activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
      subject_a = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
      site = TimekeepingSite.find(ctx[:site_id])
      cat = TimekeepingWorkCategory.find(ctx[:category_id])
      assignment = TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: subject_a.id).last!

      # Overnight shift 2026-12-12 22:00 -> 2026-12-13 06:00 (28_800s) with TWO 1800.9s qualifying meals (stored duration_seconds: 1800 each = 3600s)
      s = TimekeepingShift.create!(
        company: company, clock_subject: subject_a, module_switch: activation,
        status: "completed", entry_source: "manual_recovery",
        clocked_in_at: Time.zone.parse("2026-12-12 22:00:00 +10:00").utc,
        clocked_out_at: Time.zone.parse("2026-12-13 06:00:00 +10:00").utc,
        clock_in_work_date: Date.new(2026, 12, 12), clock_out_work_date: Date.new(2026, 12, 13),
        workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam",
        worked_seconds: 25_200, paid_break_seconds: 0, unpaid_break_seconds: 3600
      )
      [
        [ "2026-12-12 23:00:00.000 +10:00", "2026-12-12 23:30:00.900 +10:00", Date.new(2026, 12, 12), Date.new(2026, 12, 6), "m1" ],
        [ "2026-12-13 02:00:00.000 +10:00", "2026-12-13 02:30:00.900 +10:00", Date.new(2026, 12, 13), Date.new(2026, 12, 13), "m2" ]
      ].each do |bs, be, wd, ww, suf|
        TimekeepingBreak.create!(
          company: company, clock_subject: subject_a, employee: employee_a, shift: s,
          module_switch: activation, actor_user: worker_a, employee_account_link: link_a,
          break_type: "unpaid_meal", capture_channel: "manual_recovery", status: "completed",
          started_at: Time.zone.parse(bs).utc, ended_at: Time.zone.parse(be).utc,
          start_work_date: wd, end_work_date: wd, workweek_started_on: ww, timezone: "Pacific/Guam",
          duration_seconds: 1800, fully_relieved: true, qualifying_unpaid_meal: true, paid: false,
          start_action_key: "frac-#{suf}-s", end_action_key: "frac-#{suf}-e"
        )
      end
      frac_shift_id = s.id.to_s
    end

    travel_to Time.zone.parse("2026-12-14 12:00:00 +10:00") do
      token = fetch_shift_revision_token(frac_shift_id, manager_north)
      post "/api/v1/admin/timekeeping_reviews/shifts/#{frac_shift_id}/corrections",
        params: {
          action_key: "frac-meals-conserve-1",
          corrected_clocked_in_at: "2026-12-12T22:00:00.400000+10:00",
          corrected_clocked_out_at: "2026-12-13T06:00:00.600000+10:00",
          corrected_paid_break_seconds: 0,
          corrected_unpaid_break_seconds: 3600,
          reason: "Confirmed cross-date shift with two 30m0.9s meals",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: token
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:created)
      corr_shift = response.parsed_body["shift"]
      # Independently rounding the fractional slices could credit an extra second.
      expect(corr_shift.dig("effective", "worked_seconds")).to eq(25_200)
      expect(corr_shift.dig("policy_summary", "workday_worked_breakdown", "2026-12-12")).to eq(5_400)
      expect(corr_shift.dig("policy_summary", "workday_worked_breakdown", "2026-12-13")).to eq(19_800)
      expect(corr_shift.dig("compensable_time", "workweek_breakdown", "2026-12-13", "worked_seconds")).to eq(19_800)

      # Explicit zero unpaid break restores all 28_800s as compensable (7200 + 21600)
      token2 = corr_shift.dig("source_revision", "revision_token")
      post "/api/v1/admin/timekeeping_reviews/shifts/#{frac_shift_id}/corrections",
        params: {
          action_key: "frac-meals-zero-restore",
          corrected_clocked_in_at: "2026-12-12T22:00:00.400000+10:00",
          corrected_clocked_out_at: "2026-12-13T06:00:00.600000+10:00",
          corrected_paid_break_seconds: 0,
          corrected_unpaid_break_seconds: 0,
          reason: "Restored both interrupted meals as compensable",
          expected_correction_revision: 1,
          expected_decision_number: 0,
          expected_revision_token: token2
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:created)
      zero_shift = response.parsed_body["shift"]
      expect(zero_shift.dig("effective", "worked_seconds")).to eq(28_800)
      expect(zero_shift.dig("policy_summary", "workday_worked_breakdown", "2026-12-12")).to eq(7_200)
      expect(zero_shift.dig("policy_summary", "workday_worked_breakdown", "2026-12-13")).to eq(21_600)
      expect(zero_shift.dig("compensable_time", "workweek_breakdown", "2026-12-13", "worked_seconds")).to eq(21_600)
      # Its report shows six hours, but the actual day crosses the waiver limit.
      expect(zero_shift.dig("policy_summary", "workday_meal_waivers", "2026-12-13", "meal_waiver_eligible")).to be(false)

      # Hidden out-of-group (South) shift on same week with ambiguous historical cross-date deduction:
      # neither ShiftReview nor PhoneClock discloses the hidden shift ID or break durations!
      TenantScope.with_company(company.id) do
        activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        subject_a = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
        site = TimekeepingSite.find(ctx[:site_id])
        cat = TimekeepingWorkCategory.find(ctx[:category_id])
        assignment = TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: subject_a.id).last!
        h_in = Time.zone.parse("2026-12-13 22:00:00 +10:00").utc
        h_out = Time.zone.parse("2026-12-14 02:00:00 +10:00").utc
        hidden = TimekeepingShift.create!(
          company: company, clock_subject: subject_a, module_switch: activation,
          status: "completed", entry_source: "manual_recovery",
          clocked_in_at: h_in, clocked_out_at: h_out,
          clock_in_work_date: Date.new(2026, 12, 13), clock_out_work_date: Date.new(2026, 12, 14),
          workweek_started_on: Date.new(2026, 12, 13), timezone: "Pacific/Guam",
          worked_seconds: 14_400, paid_break_seconds: 0, unpaid_break_seconds: 0
        )
        p_in = TimekeepingPunch.create!(
          company: company, clock_subject: subject_a, employee: employee_a, shift: hidden,
          module_switch: activation, actor_user: worker_a, employee_account_link: link_a,
          punch_type: "clock_in", capture_channel: "phone", occurred_at: h_in,
          work_date: Date.new(2026, 12, 13), workweek_started_on: Date.new(2026, 12, 13),
          timezone: "Pacific/Guam", client_action_key: "wcr-hidden-ambig"
        )
        TimekeepingWorkChoiceRecord.create!(
          company: company, clock_subject: subject_a, employee: employee_a, shift: hidden,
          punch: p_in, punch_type: "clock_in",
          module_switch: activation, worker_assignment: assignment, assignment_version: assignment.version,
          site: site, work_category: cat, review_group_id: ctx[:south_group_id],
          capture_channel: "phone", actor_user: worker_a, employee_account_link: link_a,
          site_name_snapshot: site.name, work_category_name_snapshot: cat.name,
          recorded_at: h_in, work_date: Date.new(2026, 12, 13),
          timezone: "Pacific/Guam", client_action_key: p_in.client_action_key
        )
        TimekeepingShiftCorrection.create!(
          company: company, clock_subject: subject_a, employee: employee_a, shift: hidden,
          module_switch: activation, review_group_id: ctx[:south_group_id], actor_user: manager_south,
          revision_number: 1,
          corrected_clocked_in_at: h_in, corrected_clocked_out_at: h_out,
          corrected_clock_in_work_date: Date.new(2026, 12, 13), corrected_clock_out_work_date: Date.new(2026, 12, 14),
          corrected_workweek_started_on: Date.new(2026, 12, 13), timezone: "Pacific/Guam",
          corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 2777, corrected_worked_seconds: 11_623,
          reason: "Hidden ambiguous deduction", action_key: "hidden-ambig-corr",
          request_fingerprint: "e" * 64, recorded_at: Time.current
        )
      end

      get "/api/v1/admin/timekeeping_reviews/shifts/#{frac_shift_id}", headers: staff_headers(manager_north)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("ambiguous_cross_date_unpaid_break")
      expect(response.parsed_body["error"]).to eq(Timekeeping::PolicyEvaluator::AMBIGUOUS_CROSS_DATE_ALLOCATION_MESSAGE)
      expect(response.parsed_body.keys).to contain_exactly("code", "error")

      post "/api/v1/admin/timekeeping_reviews/shifts/#{frac_shift_id}/exceptions/attest",
        params: {
          action_key: "attest-hits-hidden-ambig",
          exception_type: "meal_waiver",
          work_date: "2026-12-13",
          reason: "Attempt attestation",
          evidence_summary: "Ref",
          expected_revision_token: token2
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("ambiguous_cross_date_unpaid_break")
      expect(response.parsed_body["error"]).to eq(Timekeeping::PolicyEvaluator::AMBIGUOUS_CROSS_DATE_ALLOCATION_MESSAGE)
      expect(response.parsed_body.keys).to contain_exactly("code", "error")
    end
  end

  describe "optional decision reason policy (p1.14)" do
    it "allows approving without a reason, replays blank/nil idempotently, renders cleanly in activity history, and still requires reasons for needs_correction, denied, and denied_unauthorized OT" do
      ctx = setup_groups_and_shifts!
      token0 = fetch_shift_revision_token(ctx[:shift_a_id], manager_north)

      # 1. Non-approved decisions and denied_unauthorized OT still reject blank/nil/whitespace reasons with clear 422 messages.
      [
        { review_status: "needs_correction", overtime_authorization_status: "not_applicable", reason: nil, expected_error: /Needs correction/ },
        { review_status: "needs_correction", overtime_authorization_status: "not_applicable", reason: "   ", expected_error: /Needs correction/ },
        { review_status: "denied", overtime_authorization_status: "not_applicable", reason: "", expected_error: /denying a shift/ },
        { review_status: "approved", overtime_authorization_status: "denied_unauthorized", reason: nil, expected_error: /denying overtime authorization/ },
        { review_status: "approved", overtime_authorization_status: "denied_unauthorized", reason: "   ", expected_error: /denying overtime authorization/ }
      ].each_with_index do |scenario, idx|
        post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
          params: {
            action_key: "req-reason-reject-#{idx}",
            review_status: scenario[:review_status],
            overtime_authorization_status: scenario[:overtime_authorization_status],
            reason: scenario[:reason],
            expected_correction_revision: 0,
            expected_decision_number: 0,
            expected_revision_token: token0
          }.to_json,
          headers: staff_headers(manager_north)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_reason")
        expect(response.parsed_body["error"]).to match(scenario[:expected_error])
      end

      # 2. Approving with a note > 1000 chars is still rejected.
      post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
        params: {
          action_key: "approve-too-long",
          review_status: "approved",
          reason: "x" * 1001,
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: token0
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_reason")

      # 3. Approving with reason omitted / nil succeeds (201) and stores NULL.
      post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
        params: {
          action_key: "approve-no-reason-1",
          review_status: "approved",
          overtime_authorization_status: "not_applicable",
          reason: nil,
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: token0
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:created)
      created_dec = response.parsed_body["decision"]
      expect(created_dec["review_status"]).to eq("approved")
      expect(created_dec["reason"]).to be_nil
      token1 = response.parsed_body.dig("shift", "source_revision", "revision_token")

      TenantScope.with_company(company.id) do
        db_dec = TimekeepingShiftReviewDecision.find(created_dec["id"])
        expect(db_dec.reason).to be_nil
      end

      # 4. Idempotent replay with "" or "   " matches the same normalized nil fingerprint (200 + replay header).
      [ "", "   " ].each do |blank_reason|
        post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
          params: {
            action_key: "approve-no-reason-1",
            review_status: "approved",
            overtime_authorization_status: "not_applicable",
            reason: blank_reason,
            expected_correction_revision: 0,
            expected_decision_number: 0,
            expected_revision_token: token0
          }.to_json,
          headers: staff_headers(manager_north)
        expect(response).to have_http_status(:ok)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(response.parsed_body.dig("decision", "id")).to eq(created_dec["id"])
        expect(response.parsed_body.dig("decision", "reason")).to be_nil
      end

      # Reusing the same action_key with a non-blank note conflicts (409).
      post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
        params: {
          action_key: "approve-no-reason-1",
          review_status: "approved",
          overtime_authorization_status: "not_applicable",
          reason: "Added a note later",
          expected_correction_revision: 0,
          expected_decision_number: 0,
          expected_revision_token: token0
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("action_key_conflict")

      # 5. Approving with blank string "" on a fresh action_key also succeeds and stores NULL,
      # and approving with an optional note trims and saves the note.
      post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
        params: {
          action_key: "approve-blank-string-2",
          review_status: "approved",
          overtime_authorization_status: "approved",
          reason: "",
          expected_correction_revision: 0,
          expected_decision_number: 1,
          expected_revision_token: token1
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("decision", "reason")).to be_nil
      token2 = response.parsed_body.dig("shift", "source_revision", "revision_token")

      post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/decisions",
        params: {
          action_key: "approve-optional-note-3",
          review_status: "approved",
          overtime_authorization_status: "approved",
          reason: "  Verified with crew lead  ",
          expected_correction_revision: 0,
          expected_decision_number: 2,
          expected_revision_token: token2
        }.to_json,
        headers: staff_headers(manager_north)
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("decision", "reason")).to eq("Verified with crew lead")

      # 6. Activity history (JSON + CSV) renders nil-reason approvals cleanly without crashes or placeholder text.
      get "/api/v1/admin/timekeeping_activity_history",
        params: { from_date: ctx[:shift_date], to_date: ctx[:shift_date], category: "review" },
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok)
      review_events = response.parsed_body["events"]
      no_reason_event = review_events.find { |e| e["id"] == "decision:#{created_dec['id']}" }
      expect(no_reason_event).to be_present
      expect(no_reason_event["action"]).to eq("review_approved")
      expect(no_reason_event["action_label"]).to eq("Shift approved")
      expect(no_reason_event["detail"]).to be_nil

      get "/api/v1/admin/timekeeping_activity_history/export",
        params: { from_date: ctx[:shift_date], to_date: ctx[:shift_date], category: "review" },
        headers: staff_headers(org_admin)
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Shift approved")
      expect(response.body).to include("Verified with crew lead")

      # 7. Database check constraint rejects whitespace-only reasons and NULL reasons when required,
      # even when bypassing ActiveRecord validations.
      TenantScope.with_company(company.id) do
        latest = TimekeepingShiftReviewDecision.where(shift_id: ctx[:shift_a_id]).latest_first.first!
        base_attrs = {
          company_id: company.id,
          clock_subject_id: latest.clock_subject_id,
          employee_id: latest.employee_id,
          shift_id: latest.shift_id,
          module_switch_id: latest.module_switch_id,
          review_group_id: latest.review_group_id,
          actor_user_id: manager_north.id,
          decision_number: latest.decision_number + 1,
          supersedes_decision_id: latest.id,
          target_source_revision: 0,
          compensable_worked_seconds: 19_800,
          request_fingerprint: "f" * 64,
          decided_at: Time.current
        }

        [
          { review_status: "approved", overtime_authorization_status: "not_applicable", reason: "   ", action_key: "db-chk-ws" },
          { review_status: "denied", overtime_authorization_status: "not_applicable", reason: nil, action_key: "db-chk-denied" },
          { review_status: "needs_correction", overtime_authorization_status: "not_applicable", reason: nil, action_key: "db-chk-corr" },
          { review_status: "approved", overtime_authorization_status: "denied_unauthorized", reason: nil, action_key: "db-chk-ot" }
        ].each do |bad|
          expect do
            TimekeepingShiftReviewDecision.transaction(requires_new: true) do
              TimekeepingShiftReviewDecision.new(base_attrs.merge(bad)).save!(validate: false)
            end
          end.to raise_error(ActiveRecord::StatementInvalid, /tk_shift_review_decisions_reason_check/)
        end
      end
    end
  end

  describe "approval stability: an approval only resets when something that touches the shift's own pay changes (B1)" do
    let(:guam_zone) { Time.find_zone("Pacific/Guam") }
    let(:review_now) { guam_zone.local(2026, 12, 22, 12, 0) }

    def b1_shift!(from, to, status: "completed")
      TenantScope.with_company(company.id) do
        activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        subject_a = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
        in_at = guam_zone.parse(from)
        out_at = to && guam_zone.parse(to)
        TimekeepingShift.create!(
          company: company, clock_subject: subject_a, module_switch: activation,
          status: status, entry_source: status == "working" ? "phone" : "manual_recovery",
          clocked_in_at: in_at.utc, clocked_out_at: out_at&.utc,
          clock_in_work_date: in_at.to_date, clock_out_work_date: out_at&.to_date,
          workweek_started_on: in_at.to_date - in_at.to_date.wday.days, timezone: "Pacific/Guam",
          worked_seconds: out_at && (out_at - in_at).to_i
        ).id
      end
    end

    def b1_close!(shift_id, to)
      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(shift_id)
        out_at = guam_zone.parse(to)
        shift.update!(status: "completed", clocked_out_at: out_at.utc, clock_out_work_date: out_at.to_date,
          worked_seconds: (out_at - shift.clocked_in_at).to_i)
      end
    end

    def b1_state(shift_id, at: review_now)
      travel_to(at) do
        get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers(manager_north)
        expect(response).to have_http_status(:ok), response.body
        response.parsed_body["shift"]
      end
    end

    def b1_approve!(shift_id)
      source = b1_state(shift_id)["source_revision"]
      travel_to(review_now) do
        post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions",
          params: {
            action_key: "b1-#{SecureRandom.hex(6)}", review_status: "approved", reason: "Hours checked",
            expected_correction_revision: source["correction_revision"], expected_decision_number: source["decision_number"],
            expected_revision_token: source["revision_token"]
          }.to_json,
          headers: staff_headers(manager_north)
        expect(response).to have_http_status(:created), response.body
      end
    end

    def b1_send_back!(shift_id)
      source = b1_state(shift_id)["source_revision"]
      travel_to(review_now) do
        post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions",
          params: {
            action_key: "b1-#{SecureRandom.hex(6)}", review_status: "needs_correction", reason: "Check the clock-out",
            expected_correction_revision: source["correction_revision"], expected_decision_number: source["decision_number"],
            expected_revision_token: source["revision_token"]
          }.to_json,
          headers: staff_headers(manager_north)
        expect(response).to have_http_status(:created), response.body
      end
    end

    def expect_approved(shift_id, at: review_now)
      state = b1_state(shift_id, at: at)
      expect(state["current_review_status"]).to eq("approved")
      expect(state.dig("source_revision", "decision_covers_current_material")).to be(true)
      expect(state["reapproval_reason"]).to be_nil
    end

    def expect_needs_reapproval(shift_id, changes:, without: [])
      state = b1_state(shift_id)
      expect(state["current_review_status"]).to eq("pending")
      expect(state.dig("latest_decision", "review_status")).to eq("approved").or be_nil
      expect(state.dig("source_revision", "decision_covers_current_material")).to be(false)
      expect(state["reapproval_reason"]["summary"]).to start_with("Approved earlier")
      expect(state["reapproval_reason"]["changes"]).to include(*changes)
      expect(state["reapproval_reason"]["changes"]).not_to include(*without) if without.any?
      state["reapproval_reason"]
    end

    before { @ctx = setup_groups_and_shifts! }

    it "keeps Monday approved through ordinary same-day and same-week punches, and resets it only when the week crosses 40 hours" do
      monday = b1_shift!("2026-12-14 08:00", "2026-12-14 08:02")
      b1_approve!(monday)
      expect_approved(monday)

      # Employee clocks in again the same day (open), then out: the audit's B1 sequence.
      second = b1_shift!("2026-12-14 13:00", nil, status: "working")
      expect_approved(monday, at: guam_zone.local(2026, 12, 14, 13, 1))
      b1_close!(second, "2026-12-14 13:02")
      expect_approved(monday)

      # An ordinary Tuesday to Friday adds 32h: the week is 32h, nothing crossed.
      %w[15 16 17 18].each { |day| b1_shift!("2026-12-#{day} 08:00", "2026-12-#{day} 16:00") }
      expect_approved(monday)

      token_before = b1_state(monday).dig("source_revision", "revision_token")
      saturday = b1_shift!("2026-12-19 08:00", "2026-12-19 18:00")
      reason = expect_needs_reapproval(monday, changes: [ "overtime" ])
      expect(reason["caused_by"]).to include("the shift on Sat Dec 19, 8:00 AM to 6:00 PM")

      # A review opened before the week crossed 40h cannot be saved over the new evidence.
      travel_to(review_now) do
        post "/api/v1/admin/timekeeping_reviews/shifts/#{monday}/decisions",
          params: {
            action_key: "b1-stale", review_status: "approved", reason: "Stale", expected_correction_revision: 0,
            expected_decision_number: 1, expected_revision_token: token_before
          }.to_json,
          headers: staff_headers(manager_north)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("stale_review_revision")
      end

      b1_approve!(monday)
      expect_approved(monday)
      expect(saturday).to be_present
    end

    # Dec 23 walkthrough: a normal phone shift approved with a lunch tapped by
    # mistake (Undo saved it as a paid break of a few seconds) went back to
    # "Needs re-approval" once the worker logged work the day before, because
    # the two separate workdays paired into one "split shift over 14 hours".
    it "keeps a shift with a sub-minute lunch approved when work is logged on the day before" do
      wednesday = b1_shift!("2026-12-16 08:00", "2026-12-16 16:30")
      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(wednesday)
        TimekeepingBreak.create!(
          company: company, clock_subject: shift.clock_subject, employee: employee_a, shift: shift,
          module_switch: shift.module_switch, actor_user: worker_a, employee_account_link: link_a,
          break_type: "unpaid_meal", capture_channel: "phone", status: "completed",
          started_at: guam_zone.parse("2026-12-16 12:00:00").utc, ended_at: guam_zone.parse("2026-12-16 12:00:20").utc,
          start_work_date: Date.new(2026, 12, 16), end_work_date: Date.new(2026, 12, 16),
          workweek_started_on: Date.new(2026, 12, 13), timezone: "Pacific/Guam",
          duration_seconds: 20, fully_relieved: nil, qualifying_unpaid_meal: false, paid: true,
          start_action_key: "tk-qa-lunch-s", end_action_key: "tk-qa-lunch-e"
        )
      end
      b1_approve!(wednesday)
      expect_approved(wednesday)

      # Logged afterwards: Tuesday 9:00 to 11:30, starting 23 hours before Wednesday's shift.
      b1_shift!("2026-12-15 09:00", "2026-12-15 11:30")
      expect_approved(wednesday)
      expect(b1_state(wednesday).dig("policy_summary", "split_shift_exceeds_14_hours")).to be(false)
    end

    def b1_correct!(shift_id, from, to)
      source = b1_state(shift_id)["source_revision"]
      travel_to(review_now) do
        post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections",
          params: {
            action_key: "b1-#{SecureRandom.hex(6)}", corrected_clocked_in_at: guam_zone.parse(from).iso8601,
            corrected_clocked_out_at: guam_zone.parse(to).iso8601, reason: "Fixed the times",
            expected_correction_revision: source["correction_revision"], expected_decision_number: source["decision_number"],
            expected_revision_token: source["revision_token"]
          }.to_json,
          headers: staff_headers(manager_north)
        expect(response).to have_http_status(:created), response.body
      end
    end

    it "keeps the counts on every shift in the dates and group while a status, alert or overtime filter narrows the list (row 65)" do
      approved = [ "2026-12-14", "2026-12-15" ].map { |day| b1_shift!("#{day} 08:00", "#{day} 12:00") }
      approved.each { |id| b1_approve!(id) }
      waiting = b1_shift!("2026-12-16 08:00", "2026-12-16 12:00")
      open = b1_shift!("2026-12-22 08:00", nil, status: "working")

      workspace = lambda do |filters|
        travel_to(review_now) do
          get "/api/v1/admin/timekeeping_reviews",
            params: { work_date_from: "2026-12-14", work_date_to: "2026-12-22" }.merge(filters), headers: staff_headers(manager_north)
          expect(response).to have_http_status(:ok), response.body
          response.parsed_body
        end
      end

      unfiltered = workspace.call({})
      expect(unfiltered["summary"]).to include(
        "total_shifts" => 4, "pending_count" => 1, "open_count" => 1, "approved_count" => 2, "denied_count" => 0, "needs_correction_count" => 0
      )

      pending = workspace.call(status: "pending")
      expect(pending["shifts"].map { |row| row["id"] }).to contain_exactly(waiting.to_s, open.to_s)
      expect(pending["summary"]).to eq(unfiltered["summary"])

      expect(workspace.call(status: "approved")["shifts"].map { |row| row["id"] }).to match_array(approved.map(&:to_s))
      [ { status: "approved" }, { status: "denied" }, { exceptions_only: "true" }, { flag: "exceptions" }, { flag: "overtime" } ].each do |filters|
        expect(workspace.call(filters)["summary"]).to eq(unfiltered["summary"]), filters.inspect
      end

      # Stuck shifts are picked in SQL, so those counts describe the stuck shifts alone.
      stuck = travel_to(guam_zone.local(2026, 12, 22, 23, 0)) do
        get "/api/v1/admin/timekeeping_reviews", params: { work_date_from: "2026-12-14", flag: "stuck", status: "approved" }, headers: staff_headers(manager_north)
        response.parsed_body
      end
      expect(stuck["shifts"]).to eq([])
      expect(stuck["summary"]).to include("total_shifts" => 1, "open_count" => 1, "stuck_count" => 1, "approved_count" => 0)
    end

    it "counts, marks and lists the same shifts under needs attention, whatever their status, and only for a reviewer" do
      approved = b1_shift!("2026-12-14 08:00", "2026-12-14 12:00")
      b1_approve!(approved)
      clean = b1_shift!("2026-12-15 08:00", "2026-12-15 12:00")
      sent_back = b1_shift!("2026-12-16 08:00", "2026-12-16 12:00")
      b1_send_back!(sent_back)
      open = b1_shift!("2026-12-22 08:00", nil, status: "working")

      call = lambda do |filters, user = manager_north|
        travel_to(review_now) do
          get "/api/v1/admin/timekeeping_reviews",
            params: { work_date_from: "2026-12-14", work_date_to: "2026-12-22" }.merge(filters), headers: staff_headers(user)
          response.parsed_body
        end
      end

      all = call.call({})
      marked = all["shifts"].select { |row| row["needs_attention"] }.map { |row| row["id"] }
      expect(marked).to contain_exactly(sent_back.to_s, open.to_s)
      expect(all["shifts"].find { |row| row["id"] == clean.to_s }["needs_attention"]).to be(false)
      expect(all["summary"]).to include("needs_attention_count" => 2, "exceptions_count" => 0)

      # A web build that sends both gets the wider list; the older one alone still means what it did.
      [ { needs_attention: "true" }, { needs_attention: "true", exceptions_only: "true" } ].each do |filters|
        listed = call.call(filters)
        expect(listed["shifts"].map { |row| row["id"] }).to match_array(marked), filters.inspect
        expect(listed["summary"]).to eq(all["summary"])
      end
      expect(call.call({ exceptions_only: "true" })["shifts"]).to eq([])
      # Only true and false are answers; "no" isn't a yes.
      %w[false 0].push("").each { |off| expect(call.call({ needs_attention: off })["shifts"].length).to eq(4), off.inspect }
      %w[no off banana].each do |word|
        refused = call.call({ needs_attention: word })
        expect(response).to have_http_status(:unprocessable_entity), word
        expect(refused["code"]).to eq("invalid_needs_attention")
      end

      client_viewer = create(:user, role: :client, client_access_level: "viewer", organization: organization, company: company, email: "viewer.rev@demo-clock.example", clerk_id: "user_rev_viewer")
      [ cross_org_admin, client_manager, client_viewer, worker_a ].each do |outsider|
        body = call.call({ needs_attention: "true" }, outsider)
        expect(response.status).to be_in([ 401, 403, 404 ]), "#{outsider.role}: #{response.status}"
        expect(body).not_to have_key("shifts")
      end
    end

    it "says which way the 14-hour split-shift span changed (row 67)" do
      morning = b1_shift!("2026-12-14 06:00", "2026-12-14 08:00")
      b1_approve!(morning)
      evening = b1_shift!("2026-12-14 19:00", "2026-12-14 21:00")

      over = expect_needs_reapproval(morning, changes: [ "split" ])["summary"]
      expect(over).to include("The time between this shift and another shift on the same day now exceeds the 14-hour split-shift limit.")
      expect(over).not_to match(/or no longer|no longer exceeds/)

      b1_approve!(morning)
      b1_correct!(evening, "2026-12-14 17:00", "2026-12-14 19:00")
      under = expect_needs_reapproval(morning, changes: [ "split" ])["summary"]
      expect(under).to include("The time between this shift and another shift on the same day no longer exceeds the 14-hour split-shift limit.")
      expect(under).not_to match(/or no longer|now exceeds/)
    end

    it "says which way the week's overtime changed, and claims neither when a time edit only moved the shift's week (row 67)" do
      monday = b1_shift!("2026-12-14 08:00", "2026-12-14 16:00")
      b1_approve!(monday)
      %w[15 16 17 18].each { |day| b1_shift!("2026-12-#{day} 08:00", "2026-12-#{day} 16:00") }
      saturday = b1_shift!("2026-12-19 08:00", "2026-12-19 10:00")
      over = expect_needs_reapproval(monday, changes: [ "overtime" ])["summary"]
      expect(over).to include("The week's hours now cross the overtime line.")

      b1_approve!(monday)
      b1_correct!(saturday, "2026-12-20 08:00", "2026-12-20 10:00")
      under = expect_needs_reapproval(monday, changes: [ "overtime" ])["summary"]
      expect(under).to include("The week's hours no longer cross the overtime line.")

      b1_approve!(saturday)
      b1_correct!(saturday, "2026-12-12 08:00", "2026-12-12 10:00")
      moved = expect_needs_reapproval(saturday, changes: %w[correction overtime])["summary"]
      expect(moved).to include("the workweek this shift counts in changed").and include("This shift was corrected")
      expect(moved).not_to include("overtime line")
    end

    it "matrix case 1: an ordinary Tuesday clock-in and out under 40h leaves Monday approved" do
      monday = b1_shift!("2026-12-14 08:00", "2026-12-14 12:00")
      b1_approve!(monday)
      b1_shift!("2026-12-15 08:00", "2026-12-15 12:00")
      expect_approved(monday)
    end

    it "matrix case 2a: overtime that lands on Monday itself needs re-approval" do
      TenantScope.with_company(company.id) { CompanyWorkweek.where(company_id: company.id).first.update!(weekly_overtime_threshold_hours: 10) }
      monday = b1_shift!("2026-12-14 08:00", "2026-12-14 16:00")
      b1_approve!(monday)
      expect_approved(monday)

      # Sunday 4h first, so Monday's last 2h become overtime.
      b1_shift!("2026-12-13 08:00", "2026-12-13 12:00")
      expect_needs_reapproval(monday, changes: [ "overtime" ], without: [ "workweek_rules" ])
    end

    it "matrix case 2b: overtime that only lands on a later day also needs re-approval, and exactly 40h does not" do
      monday = b1_shift!("2026-12-14 08:00", "2026-12-14 16:00")
      b1_approve!(monday)
      %w[15 16 17 18].each { |day| b1_shift!("2026-12-#{day} 08:00", "2026-12-#{day} 16:00") }
      # Exactly 40h: no overtime yet, Monday stays approved.
      expect_approved(monday)

      # Saturday pushes the week to 42h. Monday's own hours stay regular, but the week's
      # overtime flag and authorization state shown on Monday flip, so the approval fails safe.
      b1_shift!("2026-12-19 08:00", "2026-12-19 10:00")
      expect_needs_reapproval(monday, changes: [ "overtime" ], without: [ "workweek_rules" ])
    end

    it "reports a real workweek rule change as such, and only then" do
      monday = b1_shift!("2026-12-14 08:00", "2026-12-14 12:00")
      b1_approve!(monday)
      TenantScope.with_company(company.id) { CompanyWorkweek.where(company_id: company.id).first.update!(weekly_overtime_threshold_hours: 30) }
      expect_needs_reapproval(monday, changes: [ "workweek_rules" ])
    end

    it "scopes overtime to the workweek it is in: a shift spanning two workweeks ignores ordinary shifts in the week without overtime" do
      # Week 1 (Dec 6 to 12) is over 40h by Friday, so the shift's Saturday hour is overtime; week 2 has none.
      %w[7 8 9 10 11].each { |day| b1_shift!("2026-12-#{day.rjust(2, '0')} 08:00", "2026-12-#{day.rjust(2, '0')} 16:00") }
      spanning = b1_shift!("2026-12-12 23:00", "2026-12-13 01:00")
      b1_approve!(spanning)
      expect_approved(spanning)

      # An ordinary Monday in week 2: week 2 has no overtime, so nothing about the shift's pay moves.
      b1_shift!("2026-12-14 08:00", "2026-12-14 12:00")
      expect_approved(spanning)

      # More time in week 1, where overtime is active, does reset it.
      b1_shift!("2026-12-12 18:00", "2026-12-12 20:00")
      expect_needs_reapproval(spanning, changes: [ "neighbors" ])
    end

    it "matrix case 3: a second Monday shift that pushes the day over the 5-hour meal line needs re-approval" do
      monday = b1_shift!("2026-12-14 08:00", "2026-12-14 12:00")
      b1_approve!(monday)
      b1_shift!("2026-12-14 13:00", "2026-12-14 15:00")
      reason = expect_needs_reapproval(monday, changes: [ "meal" ])
      expect(reason["caused_by"]).to eq([ "the shift on Mon Dec 14, 1:00 PM to 3:00 PM" ])
    end

    it "matrix case 4: an overnight shift running into Monday needs re-approval, one that stays in the prior workday does not" do
      monday = b1_shift!("2026-12-14 08:00", "2026-12-14 12:00")
      b1_approve!(monday)

      # Saturday night into Sunday: crosses midnight and the workweek boundary, never touches Monday.
      b1_shift!("2026-12-12 22:00", "2026-12-13 02:00")
      expect_approved(monday)

      # Sunday night into Monday morning touches Monday's workday: it fails safe even for 30 minutes.
      b1_shift!("2026-12-13 23:30", "2026-12-14 00:30")
      expect_needs_reapproval(monday, changes: [ "neighbors" ])
    end

    it "matrix case 5: a correction to Monday itself needs re-approval" do
      monday = b1_shift!("2026-12-14 08:00", "2026-12-14 12:00")
      b1_approve!(monday)

      source = b1_state(monday)["source_revision"]
      travel_to(review_now) do
        post "/api/v1/admin/timekeeping_reviews/shifts/#{monday}/corrections",
          params: {
            action_key: "b1-correct", corrected_clocked_in_at: "2026-12-14T08:00:00+10:00",
            corrected_clocked_out_at: "2026-12-14T11:30:00+10:00", reason: "Left half an hour early",
            expected_correction_revision: source["correction_revision"], expected_decision_number: source["decision_number"],
            expected_revision_token: source["revision_token"]
          }.to_json,
          headers: staff_headers(manager_north)
        expect(response).to have_http_status(:created), response.body
      end
      expect_needs_reapproval(monday, changes: [ "correction" ])
    end

    it "never discloses an out-of-group neighbor's id or times when it causes a re-approval, in the reason or in decision metadata" do
      ctx = @ctx
      worker = create(:employee, company: company, department: nil, first_name: "Maya", last_name: "Cross", employment_type: "hourly")
      make = nil
      TenantScope.with_company(company.id) do
        activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
        subject = TimekeepingClockSubject.create!(company: company, employee: worker, subject_kind: "employee")
        site = TimekeepingSite.find(ctx[:site_id])
        category = TimekeepingWorkCategory.find(ctx[:category_id])
        assignment = TimekeepingWorkerAssignment.create!(
          company: company, clock_subject: subject, employee: worker, review_group_id: ctx[:north_group_id], version: 1,
          status: "active", assigned_by_user: org_admin, assigned_at: guam_zone.local(2026, 11, 28).utc
        )
        TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: site)
        TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: category)
        user = create(:user, role: :portal_employee, organization: organization, company: company, name: "Maya Cross",
          email: "maya.cross@demo-clock.example", clerk_id: "user_rev_b1_maya")
        link = EmployeeAccountLink.create!(user: user, company: company, employee: worker, status: "active")

        make = lambda do |from, to, group_id, suffix|
          TenantScope.with_company(company.id) do
            in_at = guam_zone.parse(from)
            out_at = guam_zone.parse(to)
            shift = TimekeepingShift.create!(
              company: company, clock_subject: subject, module_switch: activation, status: "completed", entry_source: "manual_recovery",
              clocked_in_at: in_at.utc, clocked_out_at: out_at.utc, clock_in_work_date: in_at.to_date, clock_out_work_date: out_at.to_date,
              workweek_started_on: in_at.to_date - in_at.to_date.wday.days, timezone: "Pacific/Guam",
              worked_seconds: TimekeepingShift.rounded_interval_seconds(in_at.utc, out_at.utc)
            )
            punch = TimekeepingPunch.create!(
              company: company, clock_subject: subject, employee: worker, shift: shift, module_switch: activation, actor_user: user,
              employee_account_link: link, punch_type: "clock_in", capture_channel: "phone", occurred_at: in_at.utc,
              work_date: in_at.to_date, workweek_started_on: shift.workweek_started_on, timezone: "Pacific/Guam",
              client_action_key: "b1-scope-#{suffix}"
            )
            TimekeepingWorkChoiceRecord.create!(
              company: company, clock_subject: subject, employee: worker, shift: shift, punch: punch, punch_type: "clock_in",
              module_switch: activation, worker_assignment: assignment, assignment_version: assignment.version, site: site,
              work_category: category, review_group_id: group_id, capture_channel: "phone", actor_user: user,
              employee_account_link: link, site_name_snapshot: site.name, work_category_name_snapshot: category.name,
              recorded_at: in_at.utc, work_date: in_at.to_date, timezone: "Pacific/Guam", client_action_key: punch.client_action_key
            )
            shift.id
          end
        end
      end

      in_group_id = make.call("2026-12-14 08:00", "2026-12-14 12:00", ctx[:north_group_id], "n")
      b1_approve!(in_group_id)
      expect_approved(in_group_id)

      # A South shift the same Monday takes the day over the 5-hour meal line.
      out_of_group_id = make.call("2026-12-14 13:00", "2026-12-14 15:00", ctx[:south_group_id], "s1")
      state = b1_state(in_group_id)
      expect(state["current_review_status"]).to eq("pending")
      expect(state["reapproval_reason"]["changes"]).to include("meal")
      expect(state["reapproval_reason"]["caused_by"]).to eq([ "another shift outside your review group" ])

      travel_to(review_now) do
        post "/api/v1/admin/timekeeping_reviews/shifts/#{in_group_id}/decisions",
          params: {
            action_key: "b1-scope-reapprove", review_status: "approved", reason: "Checked again",
            expected_correction_revision: 0, expected_decision_number: 1,
            expected_revision_token: state.dig("source_revision", "revision_token")
          }.to_json,
          headers: staff_headers(manager_north)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("decision", "metadata")).not_to have_key("material_components")
        expect(response.parsed_body.dig("shift", "current_decision", "metadata")).not_to have_key("material_components")
        expect(response.body).not_to include("material_components")
      end

      # Another South shift that day: a second reset, so the history holds two approvals to inspect.
      late_out_of_group_id = make.call("2026-12-14 16:00", "2026-12-14 17:00", ctx[:south_group_id], "s2")
      detail = b1_state(in_group_id)
      raw = detail.to_json
      expect(detail["reapproval_reason"]["caused_by"]).to eq([ "another shift outside your review group" ])
      expect(detail["decisions"].size).to eq(2)
      detail["decisions"].each { |decision| expect(decision["metadata"]).not_to have_key("material_components") }
      expect(raw).not_to include("material_components")
      # None of the South shifts' ids or times appear anywhere in the reviewer's view.
      [ out_of_group_id, late_out_of_group_id ].each { |id| expect(raw).not_to include("\"#{id}\"") }
      expect(raw).not_to include("T03:00:00")
      expect(raw).not_to include("T06:00:00")
      expect(raw).not_to include("1:00 PM")
    end

    it "keeps approvals recorded before this change covering the shift until something real changes, then explains generally" do
      monday = b1_shift!("2026-12-14 08:00", "2026-12-14 12:00")
      b1_shift!("2026-12-15 08:00", "2026-12-15 12:00")

      # Record the approval the way the previous release stored it: only the old-rule hash, no components.
      TenantScope.with_company(company.id) do
        shift = TimekeepingShift.find(monday)
        snapshot = Timekeeping::ShiftReview.new.effective_review_snapshot_for_shift(company: company, shift: shift, now: review_now)
        TimekeepingShiftReviewDecision.create!(
          company: company, clock_subject: shift.clock_subject, employee_id: shift.clock_subject.employee_id, shift: shift,
          module_switch: shift.module_switch, review_group: TimekeepingReviewGroup.find_by!(company_id: company.id, code: "NORTH"),
          actor_user: manager_north, decision_number: 1, target_source_revision: 0, review_status: "approved",
          overtime_authorization_status: "not_applicable", compensable_worked_seconds: 14_400, reason: "Legacy approval",
          action_key: "legacy-approval", request_fingerprint: "a" * 64, decided_at: review_now,
          metadata: { "material_evidence_fingerprint" => snapshot[:legacy_material_evidence_fingerprint] }
        )
      end
      expect_approved(monday)

      # The old rule hashed every neighbor, so an old approval resets on any new same-week shift.
      b1_shift!("2026-12-16 08:00", "2026-12-16 12:00")
      state = b1_state(monday)
      expect(state["current_review_status"]).to eq("pending")
      expect(state["reapproval_reason"]["changes"]).to eq([])
      expect(state["reapproval_reason"]["summary"]).to include("changed after it was approved")

      # Approving again records the new fingerprint and its components.
      b1_approve!(monday)
      b1_shift!("2026-12-17 08:00", "2026-12-17 12:00")
      expect_approved(monday)
    end
  end
end
