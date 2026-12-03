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
    it "allows super_admin on both activity and deploy_readiness" do
      get "/api/v1/admin/activity"
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(json["deploy_readiness"]).to be_a(Hash)

      get "/api/v1/admin/activity/deploy_readiness"
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
    end

    it "allows org_admin and admin on activity overview only, and denies them deploy_readiness" do
      [ org_admin, legacy_admin ].each do |allowed_user|
        allow_any_instance_of(Api::V1::Admin::ActivityController).to receive(:current_user).and_return(allowed_user)

        get "/api/v1/admin/activity"
        expect(response).to have_http_status(:ok), "expected #{allowed_user.role} to access /admin/activity"
        expect(response.headers["Cache-Control"]).to include("no-store")
        expect(json["deploy_readiness"]).to be_nil
        expect(json["work_in_progress"]["background_jobs"]).to be_nil

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:forbidden), "expected #{allowed_user.role} to be denied /admin/activity/deploy_readiness"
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

    it "returns explicit 403 Forbidden during a view-as support session even for a super_admin" do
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
      expect(response).to have_http_status(:forbidden)
      expect(json["code"]).to eq("view_as_forbidden")

      get "/api/v1/admin/activity/deploy_readiness", headers: headers.merge(ViewAsGrant::HEADER => token)
      expect(response).to have_http_status(:forbidden)
      expect(json["code"]).to eq("view_as_forbidden")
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
        expect(wip["counts"]).to include("open_pay_runs" => 1, "in_flight_pay_runs" => 1, "pending_reviews" => 1)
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

    it "returns safe when only the checking admin is active and other users have observed inactivity via last_active_at fallback" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        super_admin.update_columns(last_active_at: Time.current - 5.seconds, last_active_area: "admin_activity")
        # Authenticated-request fallback: last_active_at is set without any heartbeat (last_active_area: nil).
        accountant.update_columns(last_active_at: Time.current - 2.hours, last_active_area: nil)

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("safe")
        expect(json["safe_to_deploy"]).to be(true)
        expect(json["presence_coverage_known"]).to be(true)
        expect(json["only_current_user_active"]).to be(true)

        get "/api/v1/admin/activity/deploy_readiness", params: { exclude_self: "false" }
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("not_safe")
        expect(json["safe_to_deploy"]).to be(false)
        expect(json["blocking_reasons"]).to include("1 person active in the last 15 minutes")
      end
    end

    it "returns caution (not safe) when presence coverage for other users is unknown" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        super_admin.update_columns(last_active_at: Time.current - 5.seconds, last_active_area: "admin_activity")
        # No other users have last_active_at recorded yet.

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("caution")
        expect(json["safe_to_deploy"]).to be(false)
        expect(json["presence_coverage_known"]).to be(false)
        expect(json["advisory_reasons"]).to include(
          "User presence data is unavailable (no activity recorded yet for other users)"
        )
      end
    end

    it "forces not_safe when any non-requester user is active within 15 minutes even with zero visible pay runs" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        super_admin.update_columns(last_active_at: Time.current - 5.seconds, last_active_area: "admin_activity")
        accountant.update_columns(last_active_at: Time.current - 4.minutes, last_active_area: nil)

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("not_safe")
        expect(json["safe_to_deploy"]).to be(false)
        expect(json["counts"]["open_pay_runs"]).to eq(0)
        expect(json["blocking_reasons"]).to include("1 person active in the last 15 minutes")
      end
    end

    it "detects an active approved uncommitted pay run even behind more than 50 newer drafts" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        now = Time.current
        super_admin.update_columns(last_active_at: now - 5.seconds, last_active_area: "admin_activity")
        accountant.update_columns(last_active_at: now - 2.hours, last_active_area: "dashboard")

        # One active approved run (within 2h window) that would fall behind a 50-row updated_at cap.
        create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 10, 1),
          end_date: Date.new(2026, 10, 14),
          pay_date: Date.new(2026, 10, 18),
          status: "approved",
          approved_at: now - 45.minutes,
          updated_at: now - 45.minutes
        )

        # 55 newer non-blocking drafts (updated 40 minutes ago, outside 30m draft window).
        55.times do |i|
          start_d = Date.new(2025, 1, 1) + (i * 14).days
          create(
            :pay_period,
            company: company,
            start_date: start_d,
            end_date: start_d + 13.days,
            pay_date: start_d + 18.days,
            status: "draft",
            updated_at: now - 40.minutes
          )
        end

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("not_safe")
        expect(json["safe_to_deploy"]).to be(false)
        expect(json["counts"]["open_pay_runs"]).to eq(56)
        expect(json["counts"]["in_flight_pay_runs"]).to eq(1)
        expect(json["counts"]["in_flight_pay_run_companies"]).to eq(1)
        expect(json["counts"]["dormant_pay_runs"]).to eq(55)
        expect(json["blocking_reasons"]).to include("Acme Bakery Oct 1–14 is approved (not committed)")
      end
    end

    it "returns safe when only dormant calculated or approved pay runs exist" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        now = Time.current
        super_admin.update_columns(last_active_at: now - 5.seconds, last_active_area: "admin_activity")
        accountant.update_columns(last_active_at: now - 3.hours, last_active_area: "dashboard")

        dormant_calculated = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 9, 1),
          end_date: Date.new(2026, 9, 14),
          pay_date: Date.new(2026, 9, 18),
          status: "calculated",
          calculated_at: nil,
          approved_at: nil,
          updated_at: now - 14.days
        )
        dormant_approved = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 10, 1),
          end_date: Date.new(2026, 10, 14),
          pay_date: Date.new(2026, 10, 18),
          status: "approved",
          approved_at: now - 3.hours,
          updated_at: now - 3.hours
        )

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("safe")
        expect(json["safe_to_deploy"]).to be(true)
        expect(json["headline"]).to eq("Looks quiet")
        expect(json["blocking_reasons"]).to be_empty
        expect(json["counts"]).to include(
          "open_pay_runs" => 2,
          "in_flight_pay_runs" => 0,
          "in_flight_pay_run_companies" => 0,
          "dormant_pay_runs" => 2,
          "dormant_pay_run_companies" => 1
        )
        expect(json["pay_run_activity"]).to include(
          "active_window_minutes" => 120,
          "blocking_count" => 0,
          "blocking_company_count" => 0,
          "newest_blocking_activity_at" => nil,
          "dormant_count" => 2,
          "dormant_company_count" => 1
        )
        expect(json["quiet_signals"]).to include(a_string_including("2 dormant open runs across 1 company ignored"))

        get "/api/v1/admin/activity"
        expect(response).to have_http_status(:ok)
        runs_by_id = json["work_in_progress"]["pay_runs"].index_by { |r| r["id"] }
        expect(runs_by_id[dormant_calculated.id]["blocks_deploy"]).to be(false)
        expect(runs_by_id[dormant_approved.id]["blocks_deploy"]).to be(false)
      end
    end

    it "blocks deploys when a calculated pay run was touched 5 minutes ago" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        now = Time.current
        super_admin.update_columns(last_active_at: now - 5.seconds, last_active_area: "admin_activity")
        accountant.update_columns(last_active_at: now - 3.hours, last_active_area: "dashboard")

        create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 11, 16),
          end_date: Date.new(2026, 11, 29),
          pay_date: Date.new(2026, 12, 4),
          status: "calculated",
          calculated_at: now - 5.minutes,
          updated_at: now - 5.minutes
        )

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("not_safe")
        expect(json["safe_to_deploy"]).to be(false)
        expect(json["counts"]).to include("in_flight_pay_runs" => 1, "in_flight_pay_run_companies" => 1, "dormant_pay_runs" => 0)
        expect(json["pay_run_activity"]["newest_blocking_activity_at"]).to be_present
        expect(json["blocking_reasons"]).to include("Acme Bakery Nov 16–29 is calculated (not committed)")
      end
    end

    it "ignores practice workspaces, demo companies, and inactive companies even with recently touched runs" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        now = Time.current
        super_admin.update_columns(last_active_at: now - 5.seconds, last_active_area: "admin_activity")
        accountant.update_columns(last_active_at: now - 3.hours, last_active_area: "dashboard")

        demo_company = create_demo_company(organization: organization, name: "Demo Bistro")
        practice_company = create(
          :company,
          organization: organization,
          name: "Acme Bakery — Practice",
          payroll_environment: "migration_rehearsal",
          test_workspace_purpose: "sandbox",
          migration_source_company: company,
          migration_rehearsal_status: "ready"
        )
        inactive_company = create(:company, organization: organization, name: "Closed Cafe", active: false)

        [ demo_company, practice_company, inactive_company ].each do |ignored_company|
          create(
            :pay_period,
            company: ignored_company,
            start_date: Date.new(2026, 11, 16),
            end_date: Date.new(2026, 11, 29),
            pay_date: Date.new(2026, 12, 4),
            status: "calculated",
            calculated_at: now - 5.minutes,
            updated_at: now - 5.minutes
          )
        end

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("safe")
        expect(json["safe_to_deploy"]).to be(true)
        expect(json["headline"]).to eq("Looks quiet")
        expect(json["counts"]).to include(
          "open_pay_runs" => 0,
          "in_flight_pay_runs" => 0,
          "dormant_pay_runs" => 0
        )
      end
    end

    it "forces not_safe when a Solid Queue job is running even if open pay runs are dormant" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        now = Time.current
        super_admin.update_columns(last_active_at: now - 5.seconds, last_active_area: "admin_activity")
        accountant.update_columns(last_active_at: now - 3.hours, last_active_area: "dashboard")

        create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 9, 1),
          end_date: Date.new(2026, 9, 14),
          pay_date: Date.new(2026, 9, 18),
          status: "calculated",
          calculated_at: now - 10.days,
          updated_at: now - 10.days
        )

        worker = create_worker_process(now: now)
        sq_job = SolidQueue::Job.create!(
          queue_name: "default",
          class_name: "CheckPrintGenerationJob",
          arguments: "{}",
          priority: 0
        )
        SolidQueue::ReadyExecution.where(job_id: sq_job.id).delete_all
        SolidQueue::ClaimedExecution.create!(job: sq_job, process: worker)

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("not_safe")
        expect(json["safe_to_deploy"]).to be(false)
        expect(json["counts"]).to include("in_flight_pay_runs" => 0, "dormant_pay_runs" => 1, "running_jobs" => 1)
        expect(json["blocking_reasons"]).to eq([ "1 background job running" ])
      end
    end

    it "enforces exact 30m draft and 120m calculated/approved cutoffs including newer approved_at than updated_at" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        now = Time.current
        super_admin.update_columns(last_active_at: now - 5.seconds, last_active_area: "admin_activity")
        accountant.update_columns(last_active_at: now - 3.hours, last_active_area: "dashboard")

        active_draft = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 11, 1),
          end_date: Date.new(2026, 11, 14),
          pay_date: Date.new(2026, 11, 18),
          status: "draft",
          updated_at: now - 29.minutes
        )
        dormant_draft = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 10, 15),
          end_date: Date.new(2026, 10, 28),
          pay_date: Date.new(2026, 11, 1),
          status: "draft",
          updated_at: now - 31.minutes
        )
        active_calculated = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 10, 1),
          end_date: Date.new(2026, 10, 14),
          pay_date: Date.new(2026, 10, 18),
          status: "calculated",
          calculated_at: now - 119.minutes,
          updated_at: now - 119.minutes
        )
        dormant_calculated = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 9, 15),
          end_date: Date.new(2026, 9, 28),
          pay_date: Date.new(2026, 10, 2),
          status: "calculated",
          calculated_at: now - 121.minutes,
          updated_at: now - 121.minutes
        )
        approved_newer_than_updated = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 9, 1),
          end_date: Date.new(2026, 9, 14),
          pay_date: Date.new(2026, 9, 18),
          status: "approved",
          approved_at: now - 25.minutes,
          updated_at: now - 3.hours
        )

        get "/api/v1/admin/activity"
        expect(response).to have_http_status(:ok)

        readiness = json["deploy_readiness"]
        expect(readiness["status"]).to eq("not_safe")
        expect(readiness["counts"]).to include(
          "open_pay_runs" => 5,
          "in_flight_pay_runs" => 3,
          "dormant_pay_runs" => 2
        )
        expect(Time.iso8601(readiness["pay_run_activity"]["newest_blocking_activity_at"])).to be_within(1.second).of(now - 25.minutes)
        expect(Time.iso8601(readiness["pay_run_activity"]["newest_dormant_activity_at"])).to be_within(1.second).of(now - 31.minutes)

        runs_by_id = json["work_in_progress"]["pay_runs"].index_by { |r| r["id"] }
        expect(runs_by_id[active_draft.id]["blocks_deploy"]).to be(true)
        expect(runs_by_id[dormant_draft.id]["blocks_deploy"]).to be(false)
        expect(runs_by_id[active_calculated.id]["blocks_deploy"]).to be(true)
        expect(runs_by_id[dormant_calculated.id]["blocks_deploy"]).to be(false)
        expect(runs_by_id[approved_newer_than_updated.id]["blocks_deploy"]).to be(true)

        dormant_ids = json["work_in_progress"]["dormant_pay_runs"].map { |r| r["id"] }
        expect(dormant_ids).to contain_exactly(dormant_draft.id, dormant_calculated.id)
      end
    end

    it "blocks deploys when an active CheckPrintGeneration exists on a dormant or committed pay run with no Solid Queue row" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        now = Time.current
        super_admin.update_columns(last_active_at: now - 5.seconds, last_active_area: "admin_activity")
        accountant.update_columns(last_active_at: now - 3.hours, last_active_area: "dashboard")

        printer_profile = PrinterProfile.create!(
          organization: organization,
          name: "Office Laser",
          check_stock_type: "bottom_check",
          check_offset_x: 0,
          check_offset_y: 0
        )
        dormant_run = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 9, 1),
          end_date: Date.new(2026, 9, 14),
          pay_date: Date.new(2026, 9, 18),
          status: "calculated",
          calculated_at: now - 10.days,
          updated_at: now - 10.days
        )
        generation = CheckPrintGeneration.create!(
          company: company,
          pay_period: dormant_run,
          requested_by: accountant,
          printer_profile: printer_profile,
          idempotency_key: SecureRandom.uuid,
          request_digest: SecureRandom.hex(32),
          payroll_item_ids: [],
          non_employee_check_ids: [],
          printer_profile_lock_version: printer_profile.lock_version,
          starting_slot: 1,
          total_items: 1,
          status: "queued"
        )

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("not_safe")
        expect(json["safe_to_deploy"]).to be(false)
        expect(json["counts"]).to include("in_flight_pay_runs" => 1, "active_check_prints" => 1, "running_jobs" => 0, "queued_jobs" => 0)
        expect(json["blocking_reasons"]).to include(
          "Acme Bakery Sep 1–14 has a check print batch generating",
          "1 check print batch is currently generating"
        )

        # Also verify an active check print generation on a committed run blocks deploys.
        committed_run = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 11, 2),
          end_date: Date.new(2026, 11, 15),
          pay_date: Date.new(2026, 11, 20),
          status: "committed",
          updated_at: now - 5.days
        )
        generation.update!(pay_period: committed_run)

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("not_safe")
        expect(json["safe_to_deploy"]).to be(false)
        expect(json["counts"]).to include("in_flight_pay_runs" => 0, "dormant_pay_runs" => 1, "active_check_prints" => 1)
        expect(json["blocking_reasons"]).to eq([ "1 check print batch is currently generating" ])
      end
    end

    it "counts claimed, ready, and blocked executions in one statement for the deploy verdict" do
      create_worker_process
      SolidQueue::Job.create!(queue_name: "default", class_name: "CheckPrintGenerationJob", arguments: "{}", priority: 0)
      queue_count_statements = []
      capture_counts = lambda do |*args|
        sql = args.last.fetch(:sql)
        queue_count_statements << sql if sql.match?(/COUNT\(/i) && sql.match?(/solid_queue_(claimed|ready|blocked)_executions/)
      end

      ActiveSupport::Notifications.subscribed(capture_counts, "sql.active_record") do
        get "/api/v1/admin/activity/deploy_readiness"
      end

      expect(response).to have_http_status(:ok)
      expect(json["safe_to_deploy"]).to be(false)
      expect(json["counts"]).to include("running_jobs" => 0, "queued_jobs" => 1, "blocked_jobs" => 0)
      expect(queue_count_statements.size).to eq(1)
      expect(queue_count_statements.first).to include(*%w[solid_queue_claimed_executions solid_queue_ready_executions solid_queue_blocked_executions])
    end

    it "forces not_safe when Solid Queue inspection fails" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        super_admin.update_columns(last_active_at: Time.current - 5.seconds, last_active_area: "admin_activity")
        accountant.update_columns(last_active_at: Time.current - 2.hours, last_active_area: "dashboard")
        allow(SolidQueue::ClaimedExecution).to receive(:joins).and_raise(ActiveRecord::StatementInvalid, "queue DB unavailable")

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("not_safe")
        expect(json["safe_to_deploy"]).to be(false)
        expect(json["queue_available"]).to be(false)
        expect(json["blocking_reasons"]).to include("Background job queue could not be checked")
      end
    end

    it "forces not_safe when Solid Queue has only a blocked execution waiting on a lock" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        now = Time.current
        super_admin.update_columns(last_active_at: now - 5.seconds, last_active_area: "admin_activity")
        accountant.update_columns(last_active_at: now - 2.hours, last_active_area: "dashboard")

        sq_job = SolidQueue::Job.create!(
          queue_name: "default",
          class_name: "CheckPrintGenerationJob",
          arguments: "{}",
          priority: 0,
          concurrency_key: "payroll_company_#{company.id}"
        )
        SolidQueue::ReadyExecution.where(job_id: sq_job.id).delete_all
        SolidQueue::BlockedExecution.create!(
          job: sq_job,
          queue_name: sq_job.queue_name,
          priority: sq_job.priority,
          concurrency_key: sq_job.concurrency_key,
          expires_at: now + 5.minutes
        )

        get "/api/v1/admin/activity/deploy_readiness"
        expect(response).to have_http_status(:ok)
        expect(json["status"]).to eq("not_safe")
        expect(json["safe_to_deploy"]).to be(false)
        expect(json["counts"]).to include("running_jobs" => 0, "queued_jobs" => 0, "blocked_jobs" => 1)
        expect(json["blocking_reasons"]).to include("1 background job waiting on a lock")
        expect(json["quiet_signals"]).not_to include("no jobs running")
      end
    end

    it "scopes org_admin to their own organization, omits deploy verdict and platform jobs, and enforces org predicate on usage" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        other_user = create(:user, company: other_org_company, organization: other_organization, role: :manager, name: "Other Org Staff")
        other_user.update_columns(last_active_at: Time.current - 2.minutes, last_active_area: "employees", last_active_company_id: other_org_company.id)
        create(:pay_period, company: other_org_company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 29), pay_date: Date.new(2026, 12, 4), status: "calculated")
        UserDailyActivity.record_hit!(user: other_user, area: "employees", occurred_at: Time.current)

        worker = create_worker_process(now: Time.current)
        sq_job = SolidQueue::Job.create!(queue_name: "default", class_name: "InvoiceSendJob", arguments: "{}", priority: 0)
        SolidQueue::ClaimedExecution.create!(job: sq_job, process: worker)

        allow_any_instance_of(Api::V1::Admin::ActivityController).to receive(:current_user).and_return(org_admin)

        uda_queries = []
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _start, _finish, _id, payload|
          sql = payload[:sql].to_s
          uda_queries << sql if sql.include?("user_daily_activities") && sql.start_with?("SELECT")
        end

        begin
          get "/api/v1/admin/activity"
        ensure
          ActiveSupport::Notifications.unsubscribe(subscriber)
        end

        expect(response).to have_http_status(:ok)
        expect(json["meta"]["scope"]).to eq("organization")
        expect(json["deploy_readiness"]).to be_nil
        expect(json["work_in_progress"]["background_jobs"]).to be_nil
        expect(json["online_now"]["users"].map { |u| u["id"] }).not_to include(other_user.id)
        expect(json["work_in_progress"]["pay_runs"]).to be_empty
        expect(json["analytics"]["top_areas"]).to be_empty
        expect(response.body).not_to include("Coral Hardware")
        expect(response.body).not_to include("Other Org Staff")
        expect(response.body).not_to include("InvoiceSendJob")
        expect(uda_queries).not_to be_empty
        expect(uda_queries).to all(include("organization_id"))
      end
    end

    it "caches 30-day usage analytics per organization for 10 minutes" do
      travel_to Time.zone.parse("2026-11-30 22:30:00 +1000") do
        memory_cache = ActiveSupport::Cache::MemoryStore.new
        allow(Rails).to receive(:cache).and_return(memory_cache)

        UserDailyActivity.record_hit!(user: accountant, area: "employees", occurred_at: Time.current)
        allow_any_instance_of(Api::V1::Admin::ActivityController).to receive(:current_user).and_return(org_admin)

        get "/api/v1/admin/activity"
        expect(response).to have_http_status(:ok)
        expect(json["analytics"]["top_areas"].first["visits"]).to eq(1)

        # Record another hit; within the 10-minute cache window the cached analytics are served.
        UserDailyActivity.record_hit!(user: accountant, area: "employees", occurred_at: Time.current)
        get "/api/v1/admin/activity"
        expect(response).to have_http_status(:ok)
        expect(json["analytics"]["top_areas"].first["visits"]).to eq(1)

        # After 11 minutes, the cache expires and recomputes.
        travel 11.minutes
        get "/api/v1/admin/activity"
        expect(response).to have_http_status(:ok)
        expect(json["analytics"]["top_areas"].first["visits"]).to eq(2)
      end
    end
  end
end
