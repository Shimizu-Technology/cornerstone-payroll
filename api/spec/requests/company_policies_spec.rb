# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Company policies and paper acknowledgments", type: :request do
  include ActiveJob::TestHelper
  include EmployeeLinkHelpers

  let(:company) { create(:company, name: "Example Hospitality LLC") }
  let(:other_company) { create(:company, name: "Other Example Corp") }
  let(:staff) { create(:user, company: company, role: "super_admin", view_as_allowed: true, clerk_id: "user_pol_staff") }
  let(:accountant) do
    user = create(:user, company: company, role: "accountant", clerk_id: "user_pol_acct")
    create(:company_assignment, company: company, user: user, granted_by: staff)
    user
  end
  let(:manager) { create(:user, :with_client_assignment, company: company, role: "client", clerk_id: "user_pol_mgr") }
  let(:viewer) do
    create(:user, :with_client_assignment, company: company, role: "client",
      client_access_level: "viewer", clerk_id: "user_pol_viewer")
  end
  let(:portal_employee) { create(:user, company: company, role: "portal_employee", clerk_id: "user_pol_emp") }
  let(:kitchen_dept) { create(:department, company: company, name: "Kitchen") }
  let(:front_dept) { create(:department, company: company, name: "Front Desk") }
  let!(:worker_a) { create(:employee, company: company, first_name: "Alex", last_name: "Rivera", department: kitchen_dept) }
  let!(:worker_b) { create(:employee, company: company, first_name: "Jordan", last_name: "Cruz", department: front_dept) }

  def headers(user, company_id: company.id)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => company_id.to_s)
  end

  def enable_policies!(target_company = company, client_view: false)
    ModuleSwitch.turn_on!(target_company, "hr.checklists", actor: staff, expected_id: nil) unless ModuleSwitch.on?(target_company, "hr.checklists")
    ModuleSwitch.turn_on!(target_company, "hr.policies", actor: staff, expected_id: nil) unless ModuleSwitch.on?(target_company, "hr.policies")
    if client_view && !ModuleSwitch.on?(target_company, "hr.checklists.client_view")
      ModuleSwitch.turn_on!(target_company, "hr.checklists.client_view", actor: staff, expected_id: nil,
        checks: { "staff_script" => "Passed" })
    end
  end

  it "allows pre-activation policy setup with zero tasks/notifications and retains read-only staff history after turn-off" do
    # Before activation: admin setup screen is available (labeled not active yet), client sees 204, employee endpoints stay off.
    get "/api/v1/admin/policies", headers: headers(staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("active" => false, "turned_off_at" => nil, "never_activated" => true, "can_manage" => true)
    get "/api/v1/admin/policies", headers: headers(accountant)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("active" => false, "never_activated" => true, "can_manage" => false)
    get "/api/v1/client/policies", headers: headers(manager)
    expect(response).to have_http_status(:no_content)
    get "/api/v1/admin/employees/#{worker_a.id}/policies", headers: headers(staff)
    expect(response).to have_http_status(:no_content)

    # Accountant cannot create policies while off.
    post "/api/v1/admin/policies", headers: headers(accountant), as: :json, params: {
      title: "Blocked Setup Policy", version_label: "v1", effective_on: "2026-11-01",
      summary: "Blocked", master_copy_location: "Office binder"
    }
    expect(response).to have_http_status(:forbidden)

    # Admin can configure an initial policy before activation -> zero tasks, zero notifications, module_switch_id nil.
    post "/api/v1/admin/policies", headers: headers(staff), as: :json, params: {
      title: "Pre-Activation Handbook", version_label: "v1", effective_on: "2026-11-01",
      summary: "Prepared before rollout", master_copy_location: "Office binder"
    }
    expect(response).to have_http_status(:created)
    setup_policy_id = response.parsed_body.fetch("id")
    setup_version_id = response.parsed_body.dig("latest_version", "id")
    expect(CompanyPolicyVersion.find(setup_version_id).module_switch_id).to be_nil
    expect(EmployeeHrTask.where(company: company)).to be_empty
    expect(PortalNotificationEvent.where(company: company)).to be_empty

    # Updating/archiving a pre-activation policy also creates zero tasks, while publishing v2 or recording acks stays blocked.
    patch "/api/v1/admin/policies/#{setup_policy_id}", headers: headers(staff), as: :json, params: {
      ack_due_days: 21
    }
    expect(response).to have_http_status(:ok)
    expect(EmployeeHrTask.where(company: company)).to be_empty
    post "/api/v1/admin/policies/#{setup_policy_id}/versions", headers: headers(staff), as: :json, params: {
      version_label: "v2", effective_on: "2026-12-01", summary: "Blocked before active", master_copy_location: "Office binder"
    }
    expect(response).to have_http_status(:not_found)
    post "/api/v1/admin/employees/#{worker_a.id}/policy_acknowledgments", headers: headers(staff), as: :json, params: {
      company_policy_version_id: setup_version_id, acknowledged_on: PayrollBusinessClock.today.iso8601,
      paper_location: "HR binder A"
    }
    expect(response).to have_http_status(:not_found)

    # Practice copy stays completely off for policy setup.
    practice = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
    get "/api/v1/admin/policies", headers: headers(staff, company_id: practice.id)
    expect(response).to have_http_status(:no_content)
    post "/api/v1/admin/policies", headers: headers(staff, company_id: practice.id), as: :json, params: {
      title: "Practice Policy", version_label: "v1", effective_on: "2026-11-01",
      summary: "Practice", master_copy_location: "Practice binder"
    }
    expect(response).to have_http_status(:not_found)

    enable_policies!(company, client_view: true)
    post "/api/v1/admin/policies", headers: headers(staff), as: :json, params: {
      title: "Employee Handbook", version_label: "v1", effective_on: "2026-11-01",
      summary: "General workplace policy", master_copy_location: "Office binder"
    }
    expect(response).to have_http_status(:created)
    policy_id = response.parsed_body.fetch("id")
    version_id = response.parsed_body.dig("latest_version", "id")

    policies_switch = CompanyModuleSwitch.open.find_by!(company: company, key: "hr.policies")
    ModuleSwitch.turn_off!(company, "hr.policies", actor: staff, expected_id: policies_switch.id, reason: "Pause rollout")

    get "/api/v1/admin/policies", headers: headers(staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("active" => false, "turned_off_at" => be_present, "never_activated" => false, "can_manage" => false)
    expect(response.parsed_body.fetch("policies").size).to eq(2)

    get "/api/v1/client/policies", headers: headers(manager)
    expect(response).to have_http_status(:no_content)
    get "/api/v1/client/employees/#{worker_a.id}/policies", headers: headers(manager)
    expect(response).to have_http_status(:no_content)

    post "/api/v1/admin/policies", headers: headers(staff), as: :json, params: {
      title: "Blocked While Paused", version_label: "v1", effective_on: "2026-12-01",
      summary: "Paused", master_copy_location: "Office binder"
    }
    expect(response).to have_http_status(:not_found)

    post "/api/v1/admin/employees/#{worker_a.id}/policy_acknowledgments", headers: headers(staff), as: :json, params: {
      company_policy_version_id: version_id, acknowledged_on: PayrollBusinessClock.today.iso8601,
      paper_location: "HR binder A"
    }
    expect(response).to have_http_status(:not_found)

    post "/api/v1/admin/policies/#{policy_id}/versions", headers: headers(staff), as: :json, params: {
      version_label: "v2", effective_on: "2026-12-01", summary: "Update", master_copy_location: "Office binder"
    }
    expect(response).to have_http_status(:not_found)
  end

  it "publishes v1, records paper acknowledgments, publishes v2 with re-sign, reports who has v2, and handles audience changes and new hires" do
    enable_policies!(company, client_view: true)

    # Create policy scoped initially to Kitchen department only.
    post "/api/v1/admin/policies", headers: headers(staff), as: :json, params: {
      title: "Kitchen Safety Standards",
      owner_party: "client",
      audience_rule: { scope: "departments", department_ids: [ kitchen_dept.id ] },
      ack_due_days: 10,
      version_label: "v1",
      effective_on: "2026-11-01",
      summary: "Food safety and kitchen standards",
      master_copy_location: "Manager office binder, tab 1"
    }
    expect(response).to have_http_status(:created)
    policy_id = response.parsed_body.fetch("id")
    v1_id = response.parsed_body.dig("latest_version", "id")

    # Only Kitchen employee gets v1 task initially.
    expect(EmployeeHrTask.where(company: company, task_key: "policy_ack", source_id: v1_id).pluck(:employee_id)).to eq([ worker_a.id ])

    # Client manager records paper acknowledgment for worker_a on v1; completes the policy_ack task!
    post "/api/v1/client/employees/#{worker_a.id}/policy_acknowledgments", headers: headers(manager), as: :json, params: {
      company_policy_version_id: v1_id,
      acknowledged_on: PayrollBusinessClock.today.iso8601,
      paper_location: "Kitchen manager binder, page 4"
    }
    expect(response).to have_http_status(:created)
    expect(response.parsed_body).to include("method" => "paper_recorded", "paper_location" => "Kitchen manager binder, page 4")
    v1_task = EmployeeHrTask.find_by!(company: company, employee: worker_a, task_key: "policy_ack", source_id: v1_id)
    expect(v1_task.status).to eq("done")

    # Duplicate acknowledgment for same version is rejected with conflict.
    post "/api/v1/client/employees/#{worker_a.id}/policy_acknowledgments", headers: headers(manager), as: :json, params: {
      company_policy_version_id: v1_id,
      acknowledged_on: PayrollBusinessClock.today.iso8601,
      paper_location: "Duplicate"
    }
    expect(response).to have_http_status(:conflict)

    # Audience change to all_active seeds ONLY newly covered worker_b (worker_a already done on v1).
    patch "/api/v1/admin/policies/#{policy_id}", headers: headers(staff), as: :json, params: {
      audience_rule: { scope: "all_active" }
    }
    expect(response).to have_http_status(:ok)
    expect(EmployeeHrTask.where(company: company, task_key: "policy_ack", source_id: v1_id).pluck(:employee_id))
      .to match_array([ worker_a.id, worker_b.id ])
    expect(EmployeeHrTask.find_by!(employee: worker_a, source_id: v1_id).status).to eq("done")
    expect(EmployeeHrTask.find_by!(employee: worker_b, source_id: v1_id).status).to eq("open")

    # Publish v2 requiring re-acknowledgment: seeds new tasks for both, keeps v1 acknowledgment intact.
    post "/api/v1/admin/policies/#{policy_id}/versions", headers: headers(staff), as: :json, params: {
      version_label: "v2",
      effective_on: "2026-11-15",
      summary: "Updated sanitation rules",
      master_copy_location: "Manager office binder, tab 2",
      requires_reacknowledgment: true
    }
    expect(response).to have_http_status(:created)
    v2_id = response.parsed_body.dig("latest_version", "id")
    expect(PolicyAcknowledgment.where(company: company, company_policy_version_id: v1_id, employee: worker_a).count).to eq(1)
    expect(EmployeeHrTask.where(company: company, task_key: "policy_ack", source_id: v2_id, status: "open").pluck(:employee_id))
      .to match_array([ worker_a.id, worker_b.id ])
    # Superseded still-open v1 task for worker_b was cancelled.
    expect(EmployeeHrTask.find_by!(employee: worker_b, source_id: v1_id).status).to eq("cancelled")

    # Record v2 acknowledgment for worker_a only.
    post "/api/v1/client/employees/#{worker_a.id}/policy_acknowledgments", headers: headers(manager), as: :json, params: {
      company_policy_version_id: v2_id,
      acknowledged_on: PayrollBusinessClock.today.iso8601,
      paper_location: "Manager office binder, v2 sleeve"
    }
    expect(response).to have_http_status(:created)

    # Compliance report shows worker_a has v2 and worker_b is pending.
    get "/api/v1/admin/policies/#{policy_id}", headers: headers(staff)
    expect(response).to have_http_status(:ok)
    report = response.parsed_body.fetch("acknowledgments_report").index_by { |r| r.fetch("employee_id") }
    expect(report.fetch(worker_a.id)).to include("status" => "acknowledged")
    expect(report.fetch(worker_b.id)).to include("status" => "pending")

    # New hire in audience gets policy_ack task for v2 via SeedHrTasksJob.
    new_hire = nil
    perform_enqueued_jobs(only: SeedHrTasksJob) do
      new_hire = create(:employee, company: company, first_name: "Taylor", last_name: "Santos")
    end
    expect(EmployeeHrTask.exists?(company: company, employee: new_hire, task_key: "policy_ack",
      source_type: "policy_version", source_id: v2_id, status: "open")).to be(true)

    # Two companies with the exact same policy title stay completely separate.
    enable_policies!(other_company)
    post "/api/v1/admin/policies", headers: headers(staff, company_id: other_company.id), as: :json, params: {
      title: "Kitchen Safety Standards",
      version_label: "v1",
      effective_on: "2026-11-01",
      summary: "Other client policy",
      master_copy_location: "Other client binder"
    }
    expect(response).to have_http_status(:created)
    get "/api/v1/admin/policies", headers: headers(staff, company_id: other_company.id)
    expect(response.parsed_body.fetch("policies").size).to eq(1)
    expect(response.parsed_body.fetch("policies").first.fetch("id")).not_to eq(policy_id)
  end

  it "enforces role authorization across accountant, client manager, client viewer, portal employee, view-as, and wrong company" do
    enable_policies!(company, client_view: true)

    # Accountant cannot publish/create policies (:manage_client_configuration required), but CAN read & record paper ack.
    post "/api/v1/admin/policies", headers: headers(accountant), as: :json, params: {
      title: "Blocked Policy", version_label: "v1", effective_on: "2026-11-01",
      summary: "Blocked", master_copy_location: "Binder"
    }
    expect(response).to have_http_status(:forbidden)

    # Staff admin creates a Cornerstone-owned policy.
    post "/api/v1/admin/policies", headers: headers(staff), as: :json, params: {
      title: "Cornerstone Payroll Conduct", owner_party: "cornerstone",
      version_label: "v1", effective_on: "2026-11-01",
      summary: "Cornerstone owned", master_copy_location: "Cornerstone file cabinet"
    }
    expect(response).to have_http_status(:created)
    policy_id = response.parsed_body.fetch("id")
    version_id = response.parsed_body.dig("latest_version", "id")

    # Accountant can read policies and record paper ack.
    get "/api/v1/admin/policies", headers: headers(accountant)
    expect(response).to have_http_status(:ok)
    post "/api/v1/admin/employees/#{worker_a.id}/policy_acknowledgments", headers: headers(accountant), as: :json, params: {
      company_policy_version_id: version_id,
      acknowledged_on: PayrollBusinessClock.today.iso8601,
      paper_location: "Cornerstone archive",
      note: "Private staff note"
    }
    expect(response).to have_http_status(:created)

    # Client manager sees Cornerstone-owned policy as status-only (no staff note) and cannot record ack on it.
    get "/api/v1/client/employees/#{worker_a.id}/policies", headers: headers(manager)
    expect(response).to have_http_status(:ok)
    pol_row = response.parsed_body.fetch("policies").sole
    expect(pol_row).to include("status_only" => true, "writable" => false)
    expect(pol_row.fetch("current_acknowledgment")).not_to have_key("note")
    expect(pol_row.fetch("current_acknowledgment")).not_to have_key("paper_location")

    post "/api/v1/client/employees/#{worker_b.id}/policy_acknowledgments", headers: headers(manager), as: :json, params: {
      company_policy_version_id: version_id,
      acknowledged_on: PayrollBusinessClock.today.iso8601,
      paper_location: "Client binder"
    }
    expect(response).to have_http_status(:forbidden)

    # Client viewer can read, cannot record ack (even on client-owned policy).
    post "/api/v1/admin/policies", headers: headers(staff), as: :json, params: {
      title: "Attendance Policy", owner_party: "client",
      version_label: "v1", effective_on: "2026-11-01",
      summary: "Attendance rules", master_copy_location: "Front office"
    }
    client_v1_id = response.parsed_body.dig("latest_version", "id")

    get "/api/v1/client/policies", headers: headers(viewer)
    expect(response).to have_http_status(:ok)
    post "/api/v1/client/employees/#{worker_b.id}/policy_acknowledgments", headers: headers(viewer), as: :json, params: {
      company_policy_version_id: client_v1_id,
      acknowledged_on: PayrollBusinessClock.today.iso8601,
      paper_location: "Front office"
    }
    expect(response).to have_http_status(:forbidden)

    # Portal employee is denied on both admin and client endpoints.
    %w[admin client].each do |ns|
      get "/api/v1/#{ns}/policies", headers: headers(portal_employee)
      expect(response).to have_http_status(:forbidden)
      get "/api/v1/#{ns}/employees/#{worker_a.id}/policies", headers: headers(portal_employee)
      expect(response).to have_http_status(:forbidden)
    end

    # View-as grant is strictly read-only.
    post "/api/v1/auth/view_as", headers: headers(staff), as: :json, params: {
      target_type: "client", target_id: manager.id, reason: "Inspect policy status"
    }
    expect(response).to have_http_status(:created)
    view_headers = headers(staff).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))
    get "/api/v1/client/employees/#{worker_b.id}/policies", headers: view_headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("policies")).to all(include("writable" => false))
    post "/api/v1/client/employees/#{worker_b.id}/policy_acknowledgments", headers: view_headers, as: :json, params: {
      company_policy_version_id: client_v1_id,
      acknowledged_on: PayrollBusinessClock.today.iso8601,
      paper_location: "Binder"
    }
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("view_as_read_only")

    # Wrong company isolation.
    other_emp = create(:employee, company: other_company)
    get "/api/v1/client/employees/#{other_emp.id}/policies", headers: headers(manager)
    expect(response).to have_http_status(:not_found)
    get "/api/v1/admin/policies/#{policy_id}", headers: headers(staff, company_id: other_company.id)
    expect(response).to have_http_status(:not_found)
  end

  it "uses status-only client serializers for Cornerstone-owned policies across manager, viewer, and view-as" do
    enable_policies!(company, client_view: true)

    post "/api/v1/admin/policies", headers: headers(staff), as: :json, params: {
      title: "Cornerstone Privacy Standard",
      owner_party: "cornerstone",
      version_label: "v1",
      effective_on: "2026-11-01",
      summary: "Confidential internal Cornerstone policy summary",
      master_copy_location: "Cornerstone HQ Vault, Drawer 9"
    }
    expect(response).to have_http_status(:created)
    policy_id = response.parsed_body.fetch("id")
    v1_id = response.parsed_body.dig("latest_version", "id")

    post "/api/v1/admin/employees/#{worker_a.id}/policy_acknowledgments", headers: headers(staff), as: :json, params: {
      company_policy_version_id: v1_id,
      acknowledged_on: PayrollBusinessClock.today.iso8601,
      paper_location: "Cornerstone HR Cabinet 4",
      note: "Private Cornerstone staff note"
    }
    expect(response).to have_http_status(:created)

    post "/api/v1/auth/view_as", headers: headers(staff), as: :json, params: {
      target_type: "client", target_id: manager.id, reason: "Verify policy client serializer"
    }
    view_as_headers = headers(staff).merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"))

    [ headers(manager), headers(viewer), view_as_headers ].each do |client_headers|
      # Company policies index
      get "/api/v1/client/policies", headers: client_headers
      expect(response).to have_http_status(:ok)
      pol = response.parsed_body.fetch("policies").sole
      expect(pol).to include("id" => policy_id, "status_only" => true)
      %w[summary master_copy_location published_by_name].each do |key|
        expect(pol.fetch("latest_version")).not_to have_key(key)
        expect(pol.fetch("versions").sole).not_to have_key(key)
      end
      expect(response.body).not_to include("Confidential internal Cornerstone", "Cornerstone HQ Vault", staff.name)

      # Company policy detail / compliance report
      get "/api/v1/client/policies/#{policy_id}", headers: client_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("status_only" => true)
      %w[summary master_copy_location published_by_name].each do |key|
        expect(response.parsed_body.dig("policy", "latest_version")).not_to have_key(key)
      end
      row = response.parsed_body.fetch("acknowledgments_report").find { |r| r.fetch("employee_id") == worker_a.id }
      expect(row).to include("status" => "acknowledged")
      %w[paper_location recorded_by_name note].each do |key|
        expect(row).not_to have_key(key)
      end
      expect(response.body).not_to include("Cornerstone HR Cabinet 4", "Private Cornerstone staff note", staff.name)

      # Employee policy card
      get "/api/v1/client/employees/#{worker_a.id}/policies", headers: client_headers
      expect(response).to have_http_status(:ok)
      emp_pol = response.parsed_body.fetch("policies").sole
      expect(emp_pol).to include("status_only" => true, "writable" => false)
      %w[summary master_copy_location published_by_name].each do |key|
        expect(emp_pol.fetch("latest_version")).not_to have_key(key)
      end
      %w[paper_location recorded_by_name note].each do |key|
        expect(emp_pol.fetch("current_acknowledgment")).not_to have_key(key)
        expect(emp_pol.fetch("acknowledgments").sole).not_to have_key(key)
      end
    end
  end

  it "carries forward only acknowledgments satisfying the latest mandatory version across seeder, employee card, and company report" do
    enable_policies!(company, client_view: true)

    # Publish v1 (mandatory by default).
    post "/api/v1/admin/policies", headers: headers(staff), as: :json, params: {
      title: "Safety Handbook",
      owner_party: "client",
      audience_rule: { scope: "all_active" },
      version_label: "v1",
      effective_on: "2026-10-01",
      summary: "Initial handbook",
      master_copy_location: "Office binder"
    }
    expect(response).to have_http_status(:created)
    policy_id = response.parsed_body.fetch("id")
    v1_id = response.parsed_body.dig("latest_version", "id")

    # worker_a signs v1; worker_b also signs v1.
    [ worker_a, worker_b ].each do |emp|
      post "/api/v1/admin/employees/#{emp.id}/policy_acknowledgments", headers: headers(staff), as: :json, params: {
        company_policy_version_id: v1_id, acknowledged_on: "2026-10-05", paper_location: "Binder tab 1"
      }
      expect(response).to have_http_status(:created)
    end

    # Publish v2 (MANDATORY re-sign).
    post "/api/v1/admin/policies/#{policy_id}/versions", headers: headers(staff), as: :json, params: {
      version_label: "v2",
      effective_on: "2026-11-01",
      summary: "Major safety revision",
      master_copy_location: "Office binder tab 2",
      requires_reacknowledgment: true
    }
    expect(response).to have_http_status(:created)
    v2_id = response.parsed_body.dig("latest_version", "id")

    # worker_b signs v2; worker_a MISSES v2!
    post "/api/v1/admin/employees/#{worker_b.id}/policy_acknowledgments", headers: headers(staff), as: :json, params: {
      company_policy_version_id: v2_id, acknowledged_on: "2026-11-02", paper_location: "Binder tab 2"
    }
    expect(response).to have_http_status(:created)

    # Publish v3 (NO re-sign required).
    post "/api/v1/admin/policies/#{policy_id}/versions", headers: headers(staff), as: :json, params: {
      version_label: "v3",
      effective_on: "2026-11-15",
      summary: "Minor typo fix",
      master_copy_location: "Office binder tab 3",
      requires_reacknowledgment: false
    }
    expect(response).to have_http_status(:created)
    v3_id = response.parsed_body.dig("latest_version", "id")

    # Seeder: worker_a (missed mandatory v2) gets open v3 task (old open v2 task cancelled);
    # worker_b (signed mandatory v2) does NOT get a v3 task!
    expect(EmployeeHrTask.find_by!(company: company, employee: worker_a, source_id: v2_id).status).to eq("cancelled")
    expect(EmployeeHrTask.exists?(company: company, employee: worker_a, task_key: "policy_ack", source_id: v3_id, status: "open")).to be(true)
    expect(EmployeeHrTask.exists?(company: company, employee: worker_b, task_key: "policy_ack", source_id: v3_id)).to be(false)

    # Employee card: worker_a is STILL PENDING (current_acknowledgment nil, writable true); worker_b is ACKNOWLEDGED!
    get "/api/v1/admin/employees/#{worker_a.id}/policies", headers: headers(staff)
    expect(response).to have_http_status(:ok)
    a_card = response.parsed_body.fetch("policies").sole
    expect(a_card.fetch("current_acknowledgment")).to be_nil
    expect(a_card.fetch("writable")).to be(true)

    get "/api/v1/admin/employees/#{worker_b.id}/policies", headers: headers(staff)
    expect(response).to have_http_status(:ok)
    b_card = response.parsed_body.fetch("policies").sole
    expect(b_card.fetch("current_acknowledgment")).to include("company_policy_version_id" => v2_id, "version_label" => "v2")
    expect(b_card.fetch("writable")).to be(false)

    # Company compliance report & counts for v3: worker_a is PENDING, worker_b is ACKNOWLEDGED!
    get "/api/v1/admin/policies/#{policy_id}", headers: headers(staff)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("policy", "latest_version")).to include("acknowledged_count" => 1, "covered_count" => 2, "pending_count" => 1)
    report = response.parsed_body.fetch("acknowledgments_report").index_by { |r| r.fetch("employee_id") }
    expect(report.fetch(worker_a.id)).to include("status" => "pending", "acknowledged_on" => nil)
    expect(report.fetch(worker_b.id)).to include("status" => "acknowledged", "acknowledged_on" => "2026-11-02")
  end
end
