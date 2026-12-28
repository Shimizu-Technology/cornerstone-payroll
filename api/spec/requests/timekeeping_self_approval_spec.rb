# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Optional self-approval of time", type: :request do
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
    ENV[DemoOutbound::ENV_KEY] = "ana.rev@demo-clock.example,ben.rev@demo-clock.example,carla.rev@demo-clock.example,maya.cross@demo-clock.example"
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

  # Optional self-approval: an approver named in "Approvers can approve their
  # own time" reviews, sends back and corrects their own shifts like anyone
  # else's; everyone else keeps today's refusal.
  def step_up_headers(user, target_company: company)
    staff_headers(user, target_company: target_company).merge(bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true))
  end

  def make_manager_north_own_employee_a!
    TenantScope.with_company(company.id) do
      link_a.update!(status: "revoked", revoked_at: Time.current, revoked_by: org_admin)
      EmployeeAccountLink.create!(user: manager_north, company: company, employee: employee_a, status: "active")
    end
  end

  def decide(shift_id, actor, key:, status: "approved", reason: nil)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers(actor)
    revision = response.status == 200 ? response.parsed_body.dig("shift", "source_revision") : {}
    post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions",
      params: {
        action_key: key, review_status: status, reason: reason,
        expected_correction_revision: revision["correction_revision"] || 0,
        expected_decision_number: revision["decision_number"] || 0,
        expected_revision_token: revision["revision_token"] || "placeholder-token"
      }.compact.to_json,
      headers: staff_headers(actor)
    response.parsed_body
  end

  def grant_self_approval(user, as: org_admin, reason: "Owner rarely clocks in; nobody else approves their time")
    post "/api/v1/admin/timekeeping_self_approval_grants",
      params: { user_id: user.id, reason: reason }.to_json, headers: step_up_headers(as)
    response.parsed_body
  end

  it "lists an eligible approver even when more linked logins than the limit sort before them" do
    setup_groups_and_shifts!
    make_manager_north_own_employee_a!
    stub_const("Timekeeping::SelfApprovalGrants::CANDIDATE_LIMIT", 2)
    # The around hook restores the approved demo addresses after the example.
    ENV[DemoOutbound::ENV_KEY] = [ ENV[DemoOutbound::ENV_KEY], *3.times.map { |index| "aaron#{index}.rev@demo-clock.example" } ].join(",")
    TenantScope.with_company(company.id) do
      3.times do |index|
        employee = create(:employee, company: company, department: nil, first_name: "Aaron#{index}", last_name: "Early", employment_type: "hourly")
        user = create(:user, role: :portal_employee, organization: organization, company: company,
          name: "Aaron Early #{index}", email: "aaron#{index}.rev@demo-clock.example", clerk_id: "user_rev_early_#{index}")
        EmployeeAccountLink.create!(user: user, company: company, employee: employee, status: "active")
      end
    end

    get "/api/v1/admin/timekeeping_self_approval_grants", headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["candidates"].map { |row| row["id"] }).to eq([ manager_north.id.to_s ])
  end

  it "lists an eligible approver even when ineligible client managers in the organization sort before them" do
    setup_groups_and_shifts!
    make_manager_north_own_employee_a!
    stub_const("Timekeeping::SelfApprovalGrants::CANDIDATE_LIMIT", 2)
    ENV[DemoOutbound::ENV_KEY] = [ ENV[DemoOutbound::ENV_KEY], *3.times.map { |index| "abel#{index}.rev@demo-clock.example" } ].join(",")
    outsiders = TenantScope.with_company(company.id) do
      3.times.map do |index|
        employee = create(:employee, company: company, department: nil, first_name: "Abel#{index}", last_name: "Client", employment_type: "hourly")
        # Same organization, client manager of another company only: no access to this one.
        user = create(:user, role: :client, client_access_level: "manager", organization: organization, company: home_company,
          name: "Abel Client #{index}", email: "abel#{index}.rev@demo-clock.example", clerk_id: "user_rev_abel_#{index}")
        EmployeeAccountLink.create!(user: user, company: company, employee: employee, status: "active")
        user
      end
    end
    expect(outsiders.map { |user| Timekeeping::SelfApprovalGrants.approver?(user, company) }).to all(be(false))

    get "/api/v1/admin/timekeeping_self_approval_grants", headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["candidates"].map { |row| row["id"] }).to eq([ manager_north.id.to_s ])
  end

  it "keeps today's refusal while the setting is off" do
    ctx = setup_groups_and_shifts!
    make_manager_north_own_employee_a!

    get "/api/v1/admin/timekeeping_self_approval_grants", headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("enabled" => false, "grants" => [])
    expect(response.parsed_body["candidates"].map { |row| row["id"] }).to eq([ manager_north.id.to_s ])

    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}", headers: staff_headers(manager_north)
    expect(response.parsed_body.dig("shift", "self_review_blocked")).to be(true)

    body = decide(ctx[:shift_a_id], manager_north, key: "self-off")
    expect(response).to have_http_status(:forbidden)
    expect(body["code"]).to eq("self_review_forbidden")

    travel_to Time.zone.parse("#{ctx[:shift_date]} 23:55:00 +10:00") do
      post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
        params: {
          action_key: "self-off-correct", corrected_clocked_in_at: "#{ctx[:shift_date]}T08:00:00+10:00",
          corrected_clocked_out_at: "#{ctx[:shift_date]}T14:00:00+10:00", corrected_paid_break_seconds: 0,
          corrected_unpaid_break_seconds: 0, reason: "Fixing my own time", expected_correction_revision: 0,
          expected_decision_number: 0, expected_revision_token: "placeholder-token"
        }.to_json,
        headers: staff_headers(manager_north)
    end
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("self_review_forbidden")

    TenantScope.with_company(company.id) do
      expect(TimekeepingShiftReviewDecision.where(shift_id: ctx[:shift_a_id])).to be_empty
      expect(AuditLog.where(action: Timekeeping::SelfApproval::AUDIT_ACTION)).to be_empty
    end
  end

  it "lets a named approver approve, send back and fix their own shift, audited and labeled, until it is turned off" do
    ctx = setup_groups_and_shifts!
    make_manager_north_own_employee_a!

    # Turning it on needs a fresh sign-in check, a reason, and someone else.
    post "/api/v1/admin/timekeeping_self_approval_grants",
      params: { user_id: manager_north.id, reason: "Owner" }.to_json,
      headers: staff_headers(org_admin).merge(bearer(org_admin.clerk_id, fva: [ 30, 30 ], two_factor_enabled: true))
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.dig("clerk_error", "reason")).to eq("reverification-error")

    grant_self_approval(manager_north, reason: " ")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("invalid_reason")

    grant_self_approval(manager_north, as: manager_north)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("invalid_user")

    grant = grant_self_approval(manager_north)["grant"]
    expect(response).to have_http_status(:created)
    expect(grant).to include("status" => "active", "in_effect" => true, "granted_by" => org_admin.name)
    TenantScope.with_company(company.id) do
      audit = AuditLog.find_by!(action: "timekeeping_self_approval_grant#granted")
      expect(audit.user_id).to eq(org_admin.id)
      expect(audit.metadata).to include("approver_user_id" => manager_north.id, "enabled" => true)
    end

    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}", headers: staff_headers(manager_north)
    expect(response.parsed_body.dig("shift", "self_review_blocked")).to be(false)

    # Send back, then fix, then approve: each one marked and audited as self-review.
    sent_back = decide(ctx[:shift_a_id], manager_north, key: "self-send-back", status: "needs_correction", reason: "Forgot my lunch")
    expect(response).to have_http_status(:created)
    expect(sent_back.dig("decision", "metadata", "self_review")).to be(true)

    travel_to Time.zone.parse("#{ctx[:shift_date]} 23:55:00 +10:00") do
      post "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}/corrections",
        params: {
          action_key: "self-correct", corrected_clocked_in_at: "#{ctx[:shift_date]}T08:00:00+10:00",
          corrected_clocked_out_at: "#{ctx[:shift_date]}T13:00:00+10:00", corrected_paid_break_seconds: 0,
          corrected_unpaid_break_seconds: 0, reason: "Left at 1pm", expected_correction_revision: 0,
          expected_decision_number: 1, expected_revision_token: sent_back.dig("shift", "source_revision", "revision_token")
        }.to_json,
        headers: staff_headers(manager_north)
    end
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig("correction", "metadata", "self_review")).to be(true)

    approved = decide(ctx[:shift_a_id], manager_north, key: "self-approve")
    expect(response).to have_http_status(:created)
    expect(approved.dig("decision", "metadata", "self_review")).to be(true)
    expect(approved.dig("decision", "actor_user_id")).to eq(manager_north.id)

    TenantScope.with_company(company.id) do
      audits = AuditLog.where(action: Timekeeping::SelfApproval::AUDIT_ACTION).order(:id)
      expect(audits.map { |row| row.metadata["label"] }).to eq([ "Sent back own time", "Fixed own time", "Approved own time" ])
      expect(audits.map(&:user_id).uniq).to eq([ manager_north.id ])
      expect(audits.map(&:event_category).uniq).to eq([ "security" ])
      decision = TimekeepingShiftReviewDecision.find(approved.dig("decision", "id"))
      expect(Timekeeping::SelfApproval.label_for(decision)).to eq("Approved own time")
    end

    # Review history on the shift and the activity history report say so.
    get "/api/v1/admin/timekeeping_reviews/shifts/#{ctx[:shift_a_id]}", headers: staff_headers(manager_north)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("shift", "decisions").map { |row| row.dig("metadata", "self_review") }).to eq([ true, true ])
    expect(response.parsed_body.dig("shift", "corrections").map { |row| row.dig("metadata", "self_review") }).to eq([ true ])

    get "/api/v1/admin/timekeeping_activity_history",
      params: { from_date: ctx[:shift_date], to_date: ctx[:shift_date] }, headers: staff_headers(org_admin)
    expect(response).to have_http_status(:ok)
    labels = response.parsed_body["events"].select { |event| event["actor_user_id"].to_s == manager_north.id.to_s || event.dig("actor", "id").to_s == manager_north.id.to_s }
      .map { |event| event["action_label"] }
    expect(labels).to include("Approved own time", "Sent back own time", "Fixed own time")

    # A colleague's shift is unchanged: no self-review label.
    other = decide(ctx[:shift_b_id], manager_south, key: "south-approves-b")
    expect(response).to have_http_status(:created)
    expect(other.dig("decision", "metadata")).not_to have_key("self_review")

    # Turning it off restores today's refusal, and is audited.
    post "/api/v1/admin/timekeeping_self_approval_grants/#{grant['id']}/revoke",
      params: { reason: "Second approver hired" }.to_json, headers: step_up_headers(org_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("grant", "status")).to eq("revoked")
    TenantScope.with_company(company.id) do
      expect(AuditLog.find_by!(action: "timekeeping_self_approval_grant#revoked").metadata).to include("enabled" => false)
    end
    decide(ctx[:shift_a_id], manager_north, key: "self-after-revoke", status: "needs_correction", reason: "Again")
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("self_review_forbidden")
  end

  it "never lets a non-approver approve shifts, even with the setting on for someone else" do
    ctx = setup_groups_and_shifts!
    make_manager_north_own_employee_a!
    TenantScope.with_company(company.id) do
      link_b.update!(status: "revoked", revoked_at: Time.current, revoked_by: org_admin)
      EmployeeAccountLink.create!(user: unassigned_manager, company: company, employee: employee_b, status: "active")
    end

    # Not an approver: can't be named.
    grant_self_approval(unassigned_manager)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("invalid_user")

    grant_self_approval(manager_north)
    expect(response).to have_http_status(:created)

    decide(ctx[:shift_b_id], unassigned_manager, key: "unassigned-own")
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("reviewer_scope_required")
    decide(ctx[:shift_a_id], unassigned_manager, key: "unassigned-other")
    expect(response).to have_http_status(:forbidden)

    # The grant covers only the approver's own groups.
    decide(ctx[:shift_b_id], manager_north, key: "north-on-south")
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

    # Staff without Client management can't see or change the setting.
    get "/api/v1/admin/timekeeping_self_approval_grants", headers: staff_headers(plain_accountant)
    expect(response).to have_http_status(:forbidden)
    post "/api/v1/admin/timekeeping_self_approval_grants",
      params: { user_id: manager_north.id, reason: "x" }.to_json, headers: step_up_headers(plain_accountant)
    expect(response).to have_http_status(:forbidden)
  end

  it "refuses cross-company access and keeps a grant to its own company" do
    ctx = setup_groups_and_shifts!
    make_manager_north_own_employee_a!
    grant = grant_self_approval(manager_north)["grant"]
    expect(response).to have_http_status(:created)

    get "/api/v1/admin/timekeeping_self_approval_grants", headers: staff_headers(cross_org_admin)
    expect(response.status).to be_in([ 403, 404 ])
    post "/api/v1/admin/timekeeping_self_approval_grants/#{grant['id']}/revoke",
      params: { reason: "Not mine" }.to_json, headers: step_up_headers(cross_org_admin)
    expect(response.status).to be_in([ 403, 404 ])

    # The other organization's own company never sees this grant, and can't revoke it by id.
    get "/api/v1/admin/timekeeping_self_approval_grants", headers: staff_headers(cross_org_admin, target_company: other_demo_company)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["grants"]).to eq([])
    post "/api/v1/admin/timekeeping_self_approval_grants/#{grant['id']}/revoke",
      params: { reason: "Not mine" }.to_json, headers: step_up_headers(cross_org_admin, target_company: other_demo_company)
    expect(response).to have_http_status(:not_found)

    decide(ctx[:shift_a_id], cross_org_admin, key: "cross-org")
    expect(response.status).to be_in([ 403, 404 ])
    TenantScope.with_company(company.id) do
      expect(TimekeepingSelfApprovalGrant.find(grant["id"]).revoked?).to be(false)
      expect(TimekeepingShiftReviewDecision.where(shift_id: ctx[:shift_a_id])).to be_empty
    end
  end
end
