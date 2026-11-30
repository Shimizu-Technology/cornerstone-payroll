# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin activity overview and deploy readiness", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization, name: "Harbor Services") }
  let(:other_organization) { create(:organization, name: "Coral Group") }
  let(:company) { create(:company, organization: organization, name: "Acme Bakery") }
  let(:other_org_company) { create(:company, organization: other_organization, name: "Coral Hardware") }

  let(:super_admin) { create(:user, company: company, organization: organization, role: :super_admin, name: "Platform Admin", view_as_allowed: true, clerk_id: "user_activity_sa") }
  let(:org_admin) { create(:user, company: company, organization: organization, role: :org_admin, name: "Org Admin") }
  let(:legacy_admin) { create(:user, company: company, organization: organization, role: :admin, name: "Firm Admin") }
  let(:manager) { create(:user, company: company, organization: organization, role: :manager, name: "Payroll Manager") }
  let(:accountant) { create(:user, company: company, organization: organization, role: :accountant, name: "Staff Accountant") }
  let(:client_user) do
    create(:user, :with_client_assignment, company: company, organization: organization, role: :client, name: "Client Contact", clerk_id: "user_activity_client")
  end
  let(:employee_user) { create(:user, company: company, organization: organization, role: :employee, name: "Employee User") }
  let(:portal_employee) { create(:user, company: company, organization: organization, role: :portal_employee, name: "Portal Employee") }

  let(:current) { super_admin }

  before do
    CompanyAssignment.create!(user: manager, company: company)
    CompanyAssignment.create!(user: accountant, company: company)
    allow_any_instance_of(Api::V1::Admin::ActivityController).to receive(:current_user) { current }
    allow_any_instance_of(Api::V1::Admin::ActivityController).to receive(:current_company_id).and_return(company.id)
  end

  def json
    response.parsed_body
  end

  def create_worker_process(now: Time.current)
    SolidQueue::Process.create!(
      kind: "Worker",
      last_heartbeat_at: now,
      pid: 12_345,
      hostname: "worker-test",
      name: "worker-#{SecureRandom.hex(4)}"
    )
  end

  describe "authorization" do
    it "allows super_admin, org_admin, and admin on both activity and deploy_readiness" do
      [ super_admin, org_admin, legacy_admin ].each do |allowed_user|
        allow_any_instance_of(Api::V1::Admin::ActivityController).to receive(:current_user).and_return(allowed_user)

        get "/api/v1/admin/activity"
        expect(response).to have_http_status(:ok), "expected #{allowed_user.role} to access /admin/activity"
        expect(response.headers["Cache-Control"]).to include("no-store")

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok), "expected #{allowed_user.role} to access /admin/activity/deploy_readiness"
      end
    end

    it "denies manager, accountant, client, employee, and portal_employee" do
      [ manager, accountant, client_user, employee_user, portal_employee ].each do |denied_user|
        allow_any_instance_of(Api::V1::Admin::ActivityController).to receive(:current_user).and_return(denied_user)

        get "/api/v1/admin/activity"
        expect(response).to have_http_status(:forbidden), "expected #{denied_user.role} to be denied /admin/activity"

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:forbidden), "expected #{denied_user.role} to be denied /admin/activity/deploy_readiness"
      end
    end
  end

  describe "view-as support session denial" do
    include EmployeeLinkHelpers

    around do |example|
      saved_mfa = ENV["REQUIRE_MFA"]
      ENV["REQUIRE_MFA"] = "true"
      example.run
    ensure
      ENV["REQUIRE_MFA"] = saved_mfa
    end

    it "denies access during a view-as support session even for a super_admin" do
      allow_any_instance_of(Api::V1::Admin::ActivityController).to receive(:current_user).and_call_original
      allow_any_instance_of(Api::V1::Admin::ActivityController).to receive(:current_company_id).and_call_original

      headers = bearer(super_admin.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true)
      post "/api/v1/auth/view_as",
        params: { target_type: "client", target_id: client_user.id, reason: "Verify support view restriction" },
        as: :json,
        headers: headers.merge("X-Company-Id" => company.id.to_s)
      expect(response).to have_http_status(:created)
      token = response.parsed_body.fetch("token")

      get "/api/v1/admin/activity", headers: headers.merge(ViewAsGrant::HEADER => token)
      expect(response).to have_http_status(:not_found)
      expect(json["code"]).to eq("view_as_unavailable")

      get "/api/v1/admin/activity/deploy_readiness", headers: headers.merge(ViewAsGrant::HEADER => token)
      expect(response).to have_http_status(:not_found)
      expect(json["code"]).to eq("view_as_unavailable")
    end
  end

  describe "presence, work in progress, deploy readiness, and 30-day analytics" do
    it "reports online users, uncommitted runs, pending reviews, jobs, verdict, and analytics" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        now = Time.current
        super_admin.update_columns(last_active_at: now - 10.seconds, last_active_area: "admin_activity", last_active_company_id: company.id)

        calc_period = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 11, 16),
          end_date: Date.new(2026, 11, 29),
          pay_date: Date.new(2026, 12, 4),
          status: "calculated",
          calculated_by_id: accountant.id,
          calculated_at: now - 8.minutes,
          updated_at: now - 8.minutes
        )
        accountant.update_columns(
          last_active_at: now - 3.minutes,
          last_active_company_id: company.id,
          last_active_area: "pay_run_detail",
          last_active_pay_period_id: calc_period.id
        )

        client_user.update_columns(
          last_active_at: now - 10.minutes,
          last_active_company_id: company.id,
          last_active_area: "client_portal_home"
        )

        # Inactive user from 3 hours ago should not appear in online_now
        manager.update_columns(last_active_at: now - 3.hours, last_active_area: "employees")

        # Committed pay period should not appear in work_in_progress
        create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 11, 2),
          end_date: Date.new(2026, 11, 15),
          pay_date: Date.new(2026, 11, 20),
          status: "committed"
        )

        # Demo company open pay period should not appear or block deploys
        demo_company = create_demo_company(organization: organization, name: "Demo Kitchen")
        create(
          :pay_period,
          company: demo_company,
          start_date: Date.new(2026, 11, 16),
          end_date: Date.new(2026, 11, 29),
          pay_date: Date.new(2026, 12, 4),
          status: "calculated"
        )

        # Pending portal submission
        PayrollSubmissionPeriod.create!(
          company: company,
          start_date: Date.new(2026, 11, 16),
          end_date: Date.new(2026, 11, 29),
          source: "schedule",
          status: "submitted",
          status_changed_at: now - 20.minutes,
          status_changed_by: client_user
        )

        # Running Solid Queue job (must never leak arguments!)
        worker = create_worker_process(now: now)
        sq_job = SolidQueue::Job.create!(
          queue_name: "default",
          class_name: "CheckPrintGenerationJob",
          arguments: { secret_arg: "do-not-expose" }.to_json,
          priority: 0
        )
        SolidQueue::ClaimedExecution.create!(job: sq_job, process: worker)

        # 30-day usage analytics seed
        UserDailyActivity.record_hit!(user: accountant, area: "pay_run_detail", occurred_at: now)
        UserDailyActivity.record_hit!(user: accountant, area: "pay_run_detail", occurred_at: now)
        UserDailyActivity.record_hit!(user: client_user, area: "client_portal_home", occurred_at: now - 2.days)
        AuditLog.record!(
          user: manager,
          organization_id: organization.id,
          company_id: company.id,
          action: "employees#update",
          record_type: "employees",
          record_id: 1
        )

        get "/api/v1/admin/activity"
        expect(response).to have_http_status(:ok)

        readiness = json["deploy_readiness"]
        expect(readiness["status"]).to eq("not_safe")
        expect(readiness["safe_to_deploy"]).to be(false)
        expect(readiness["headline"]).to eq("Not yet")
        expect(readiness["blocking_reasons"]).to include(
          "2 people active in the last 15 minutes",
          "Acme Bakery Nov 16–29 is calculated (not committed)",
          "1 background job running"
        )

        online = json["online_now"]
        expect(online["counts"]).to include("last_5m" => 2, "last_15m" => 3, "last_60m" => 3)
        acct_entry = online["users"].find { |u| u["id"] == accountant.id }
        expect(acct_entry["area_label"]).to eq("Payroll run · Acme Bakery · Nov 16–29")
        expect(acct_entry["company_name"]).to eq("Acme Bakery")

        client_entry = online["users"].find { |u| u["id"] == client_user.id }
        expect(client_entry["area_label"]).to eq("Client portal home")
        expect(client_entry["role_group"]).to eq("client")

        expect(online["users"].map { |u| u["id"] }).not_to include(manager.id)

        wip = json["work_in_progress"]
        expect(wip["pay_runs"].size).to eq(1)
        expect(wip["pay_runs"].first).to include(
          "company_name" => "Acme Bakery",
          "status" => "calculated",
          "last_touched_by" => "Staff Accountant",
          "blocks_deploy" => true
        )
        expect(wip["pending_reviews"].size).to eq(1)
        expect(wip["pending_reviews"].first).to include("kind" => "portal_submission", "company_name" => "Acme Bakery")

        expect(wip["background_jobs"]["worker_online"]).to be(true)
        expect(wip["background_jobs"]["running_count"]).to eq(1)
        expect(wip["background_jobs"]["jobs"].first["class_name"]).to eq("CheckPrintGenerationJob")
        expect(response.body).not_to include("do-not-expose")

        analytics = json["analytics"]
        expect(analytics["daily_active_users"].size).to eq(30)
        today_bucket = analytics["daily_active_users"].last
        expect(today_bucket["staff"]).to eq(2)
        expect(analytics["summary"]["unique_clients"]).to eq(1)
        expect(analytics["top_areas"].first).to include("area" => "pay_run_detail", "label" => "Payroll run", "visits" => 2)
      end
    end

    it "returns safe when only the checking admin is active, and supports exclude_self=false for scripts" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        super_admin.update_columns(last_active_at: Time.current - 5.seconds, last_active_area: "admin_activity")

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("safe")
        expect(json["safe_to_deploy"]).to be(true)
        expect(json["only_current_user_active"]).to be(true)

        get "/api/v1/admin/activity/deploy_readiness", params: { exclude_self: "false" }
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("not_safe")
        expect(json["safe_to_deploy"]).to be(false)
        expect(json["blocking_reasons"]).to include("1 person active in the last 15 minutes")
      end
    end

    it "scopes org_admin to their own organization and hides other organizations and global job details" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        other_user = create(:user, company: other_org_company, organization: other_organization, role: :manager, name: "Other Org Staff")
        other_user.update_columns(last_active_at: Time.current - 2.minutes, last_active_area: "employees", last_active_company_id: other_org_company.id)
        create(:pay_period, company: other_org_company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 29), pay_date: Date.new(2026, 12, 4), status: "calculated")
        UserDailyActivity.record_hit!(user: other_user, area: "employees", occurred_at: Time.current)

        worker = create_worker_process(now: Time.current)
        sq_job = SolidQueue::Job.create!(queue_name: "default", class_name: "InvoiceSendJob", arguments: "{}", priority: 0)
        SolidQueue::ClaimedExecution.create!(job: sq_job, process: worker)

        allow_any_instance_of(Api::V1::Admin::ActivityController).to receive(:current_user).and_return(org_admin)

        get "/api/v1/admin/activity"
        expect(response).to have_http_status(:ok)
        expect(json["meta"]["scope"]).to eq("organization")
        expect(json["online_now"]["users"].map { |u| u["id"] }).not_to include(other_user.id)
        expect(json["work_in_progress"]["pay_runs"]).to be_empty
        expect(json["analytics"]["top_areas"]).to be_empty
        expect(json["work_in_progress"]["background_jobs"]["running_count"]).to eq(1)
        expect(json["work_in_progress"]["background_jobs"]["jobs"]).to be_empty
        expect(response.body).not_to include("Coral Hardware")
        expect(response.body).not_to include("Other Org Staff")
      end
    end
  end
end
