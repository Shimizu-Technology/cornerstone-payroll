# frozen_string_literal: true

require "rails_helper"

RSpec.describe "AP-6: worker withdraw and change requests on pending time", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let(:company) do
    create(:company, organization: organization, name: "Harbor Withdraw Demo Co", payroll_environment: "live", demo: true,
      subdomain_slug: "harbor-withdraw-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-withdraw-demo" })
  end
  let(:other_company) do
    create(:company, organization: other_organization, name: "Other Withdraw Demo Co", payroll_environment: "live", demo: true,
      subdomain_slug: "other-withdraw-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "other-withdraw-demo" })
  end
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_ap6_admin") }
  let(:cross_admin) { create(:user, role: :org_admin, organization: other_organization, company: other_company, clerk_id: "user_ap6_cross") }
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", employment_type: "hourly") }
  let(:coworker) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos", employment_type: "hourly") }
  let(:worker) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz",
      email: "ana.ap6@demo-clock.example", clerk_id: "user_ap6_ana")
  end
  let(:coworker_user) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ben Santos",
      email: "ben.ap6@demo-clock.example", clerk_id: "user_ap6_ben")
  end
  let(:client_manager) { portal_client(company, "manager") }
  let(:client_viewer) { portal_client(company, "viewer") }
  let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }
  let!(:coworker_link) { EmployeeAccountLink.create!(user: coworker_user, company: company, employee: coworker, status: "active") }
  let(:guam) { Time.find_zone("Pacific/Guam") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "ana.ap6@demo-clock.example,ben.ap6@demo-clock.example,manager@ap6-client.example,viewer@ap6-client.example"
    travel_to(guam.local(2026, 12, 4))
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
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)

    in_tenant do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek")
      group = TimekeepingReviewGroup.create!(company: company, name: "AP6 Group", status: "active", created_by_user: admin)
      [ employee, coworker ].each do |person|
        EmployeeWorkProfile.create!(company: company, employee: person, effective_on: Date.new(2026, 1, 1), pay_basis: "hourly",
          overtime_status: "nonexempt", timekeeping_mode: "manual", source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: admin, confirmed_at: Time.current)
        subject = TimekeepingClockSubject.create!(company: company, employee: person, subject_kind: "employee")
        TimekeepingWorkerAssignment.create!(company: company, clock_subject: subject, employee: person, review_group: group,
          version: 1, status: "active", assigned_by_user: admin, assigned_at: guam.local(2026, 12, 1).utc)
      end
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: admin, status: "active",
        assigned_by_user: admin, assigned_at: Time.current)
    end
  end

  def portal_client(target, level)
    create(:user, organization: organization, company: target, role: :client, client_access_level: level,
      email: "#{level}@ap6-client.example", clerk_id: "user_ap6_client_#{level}").tap do |user|
      CompanyAssignment.create!(user: user, company: target)
    end
  end

  def in_tenant(&)
    TenantScope.with_company(company.id, &)
  end

  def worker_headers(user = worker, employee_link = link)
    bearer(user.clerk_id).merge("X-Employee-Link-Id" => employee_link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def staff_headers(user = admin, target: company)
    bearer(user.clerk_id).merge("X-Company-Id" => target.id.to_s, "X-Organization-Id" => target.organization_id.to_s,
      "CONTENT_TYPE" => "application/json")
  end

  def client_headers(user)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def worker_post(path, params, user: worker, employee_link: link)
    post "/api/v1/employee/clock/#{path}", params: params.to_json, headers: worker_headers(user, employee_link)
  end

  # "Log completed work" (AP-3): a whole finished shift the worker enters for review.
  def log_work!(key, from: "09:00", to: "12:00", date: "2026-12-06", user: worker, employee_link: link)
    worker_post("recoveries", { action_key: key, recovery_kind: "completed_work", reason: "",
      clocked_in_at: "#{date}T#{from}:00+10:00", clocked_out_at: "#{date}T#{to}:00+10:00" }, user: user, employee_link: employee_link)
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("shift", "id")
  end

  def review_tokens(shift_id)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers
    expect(response).to have_http_status(:ok), response.body
    revision = response.parsed_body.dig("shift", "source_revision")
    { expected_correction_revision: revision["correction_revision"], expected_decision_number: revision["decision_number"],
      expected_revision_token: revision["revision_token"] }
  end

  def request_change!(shift_id, key: "chg-1", from: "09:00", to: "13:00", break_minutes: nil)
    worker_post("entry_changes/change_requests", { action_key: key, shift_id: shift_id, reason: "I stayed until 1 to finish the count.",
      clocked_in_at: "2026-12-06T#{from}:00+10:00", clocked_out_at: "2026-12-06T#{to}:00+10:00", unpaid_break_minutes: break_minutes })
  end

  describe "withdrawing a pending entry" do
    it "withdraws the worker's own logged work, keeps it as a read-only record, frees the time and replays safely" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        shift_id = log_work!("cw-1")
        get "/api/v1/employee/clock/entry_changes", headers: worker_headers
        row = response.parsed_body["shifts"].find { |item| item["shift_id"] == shift_id }
        expect(row).to include("can_withdraw" => true, "can_request_change" => true)

        params = { action_key: "wd-1", shift_id: shift_id, reason: "Logged the wrong day." }
        worker_post("entry_changes/withdrawals", params)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body["withdrawal"]).to include("kind" => "withdrawal", "status" => "withdrawn", "reason" => "Logged the wrong day.")

        worker_post("entry_changes/withdrawals", params)
        expect(response).to have_http_status(:ok)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")

        worker_post("entry_changes/withdrawals", params.merge(reason: "Something else"))
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("entry_change_key_reused")

        in_tenant do
          shift = TimekeepingShift.find(shift_id)
          expect(shift).to have_attributes(status: "withdrawn", entry_source: "manual_recovery", worked_seconds: 3 * 3600)
          expect(shift.clocked_in_at).to eq(guam.parse("2026-12-06 09:00:00").utc)
          expect(shift.clocked_out_at).to eq(guam.parse("2026-12-06 12:00:00").utc)
          expect(TimekeepingPunch.where(shift_id: shift_id).count).to eq(2)
          expect(TimekeepingShift.not_undone.where(id: shift_id)).to be_empty
          expect(AuditLog.where(action: "timekeeping_shift#withdraw", record_id: shift_id).count).to eq(1)
          expect(TimekeepingShiftChangeRequest.where(shift_id: shift_id).count).to eq(1)
        end

        # Read-only in the worker's history, gone from the review queue.
        get "/api/v1/employee/clock/entry_changes", headers: worker_headers
        body = response.parsed_body
        expect(body["shifts"].map { |item| item["shift_id"] }).not_to include(shift_id)
        expect(body["withdrawn_entries"].sole).to include("shift_id" => shift_id, "reason" => "Logged the wrong day.", "worked_seconds" => 10_800)
        get "/api/v1/employee/clock", headers: worker_headers
        expect(response.parsed_body["recent_shifts"].map { |item| item["id"] }).not_to include(shift_id)
        get "/api/v1/admin/timekeeping_reviews", headers: staff_headers
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["shifts"].map { |item| item["id"] }).not_to include(shift_id)
        get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers
        expect(response).to have_http_status(:not_found)

        # The same hours can be entered again.
        log_work!("cw-again")
      end
    end

    it "cancels the entry's open change request" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        shift_id = log_work!("cw-2")
        request_change!(shift_id)
        expect(response).to have_http_status(:created), response.body
        worker_post("entry_changes/withdrawals", { action_key: "wd-2", shift_id: shift_id, reason: "Never mind, wrong day." })
        expect(response).to have_http_status(:created), response.body
        in_tenant do
          change = TimekeepingShiftChangeRequest.find_by!(shift_id: shift_id, kind: "change")
          expect(change).to have_attributes(status: "cancelled", decided_by_user_id: worker.id)
        end
      end
    end

    it "refuses live punches, reviewed entries, locked periods, a missing reason and other people's entries" do
      phone_shift_id = nil
      travel_to(guam.parse("2026-12-05 08:00:00")) do
        worker_post("in", { action_key: "live-in" })
        phone_shift_id = response.parsed_body.dig("shift", "id")
      end
      travel_to(guam.parse("2026-12-05 12:00:00")) { worker_post("out", { action_key: "live-out" }) }

      travel_to(guam.parse("2026-12-06 18:00:00")) do
        worker_post("entry_changes/withdrawals", { action_key: "wd-phone", shift_id: phone_shift_id, reason: "Mistake" })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("entry_not_withdrawable")

        logged_id = log_work!("cw-3")
        worker_post("entry_changes/withdrawals", { action_key: "wd-blank", shift_id: logged_id, reason: " " })
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("invalid_reason")

        # A coworker can't see or withdraw it, and nor can anyone from another company.
        worker_post("entry_changes/withdrawals", { action_key: "wd-other", shift_id: logged_id, reason: "Not mine" },
          user: coworker_user, employee_link: coworker_link)
        expect(response).to have_http_status(:not_found)

        # Reviewed: a decision exists.
        tokens = review_tokens(logged_id)
        post "/api/v1/admin/timekeeping_reviews/shifts/#{logged_id}/decisions",
          params: { action_key: "dec-1", review_status: "approved", **tokens }.to_json, headers: staff_headers
        expect(response).to have_http_status(:created), response.body
        worker_post("entry_changes/withdrawals", { action_key: "wd-reviewed", shift_id: logged_id, reason: "Mistake" })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("entry_not_withdrawable")
        request_change!(logged_id, key: "chg-approved")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("change_not_allowed")
        # The worker is told why, and who to ask: the person who approved it, or their manager.
        expect(response.parsed_body["error"]).to start_with("This day is approved, so it can't be changed here")
        expect(response.parsed_body["error"]).to end_with(", who approved it, or your manager to fix it.")
        get "/api/v1/employee/clock/entry_changes", headers: worker_headers
        approved_row = response.parsed_body["shifts"].find { |row| row["shift_id"] == logged_id.to_s }
        expect(approved_row).to include("can_request_change" => false)
        expect(approved_row["change_blocked_reason"]).to start_with("This day is approved")

        locked_id = log_work!("cw-locked", date: "2026-12-05", from: "13:00", to: "15:00")
        in_tenant do
          TimekeepingPeriodLock.create!(company: company, starts_on: Date.new(2026, 12, 5), ends_on: Date.new(2026, 12, 5), status: "locked",
            lock_reason: "Reviewed", locked_by_user: admin, locked_at: Time.current, action_key: "ap6-lock", request_fingerprint: "f" * 64)
        end
        worker_post("entry_changes/withdrawals", { action_key: "wd-locked", shift_id: locked_id, reason: "Mistake" })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("period_locked")
        request_change!(locked_id, key: "chg-locked")
        expect(response.parsed_body["code"]).to eq("period_locked")

        in_tenant do
          expect(TimekeepingShift.where(id: [ phone_shift_id, logged_id, locked_id ]).pluck(:status)).to all(eq("completed"))
          expect(TimekeepingShiftChangeRequest.count).to eq(0)
        end
      end
    end

    it "refuses Sign in as and a different company's link" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        shift_id = log_work!("cw-act")
        post "/api/v1/employee/clock/entry_changes/withdrawals",
          params: { action_key: "wd-act", shift_id: shift_id, reason: "x" }.to_json,
          headers: bearer(worker.clerk_id, act: { "sub" => "user_support" }).merge("X-Employee-Link-Id" => link.id.to_s,
            "CONTENT_TYPE" => "application/json")
        expect(response.status).to be_in([ 401, 403, 404 ])
        in_tenant { expect(TimekeepingShift.find(shift_id).status).to eq("completed") }
      end
    end
  end

  describe "requesting a change" do
    it "keeps the shift untouched, allows one open request, and a reviewer applies it as a correction" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        shift_id = log_work!("cw-chg")
        request_change!(shift_id, break_minutes: 30)
        expect(response).to have_http_status(:created), response.body
        request_id = response.parsed_body.dig("change_request", "id")
        request_change!(shift_id, break_minutes: 30)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        request_change!(shift_id, key: "chg-dup", to: "14:00")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("change_request_open")
        in_tenant do
          expect(TimekeepingShift.find(shift_id)).to have_attributes(status: "completed", worked_seconds: 10_800)
          expect(TimekeepingShiftCorrection.where(shift_id: shift_id)).to be_empty
        end

        get "/api/v1/admin/timekeeping_shift_change_requests", headers: staff_headers
        expect(response).to have_http_status(:ok), response.body
        listed = response.parsed_body
        expect(listed["can_decide"]).to be(true)
        expect(listed["requests"].sole).to include("id" => request_id, "shift_id" => shift_id, "worker_name" => "Ana Cruz",
          "requested_unpaid_break_seconds" => 1800)

        tokens = review_tokens(shift_id)
        post "/api/v1/admin/timekeeping_shift_change_requests/#{request_id}/approve",
          params: { action_key: "apply-1", note: "Matches the count sheet.", **tokens }.to_json, headers: staff_headers
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("change_request", "status")).to eq("approved")
        post "/api/v1/admin/timekeeping_shift_change_requests/#{request_id}/approve",
          params: { action_key: "apply-1", note: "Matches the count sheet.", **tokens }.to_json, headers: staff_headers
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")

        in_tenant do
          shift = TimekeepingShift.find(shift_id)
          expect(shift.clocked_out_at).to eq(guam.parse("2026-12-06 12:00:00").utc) # the recorded entry is kept
          correction = TimekeepingShiftCorrection.find_by!(shift_id: shift_id)
          expect(correction).to have_attributes(actor_user_id: admin.id, corrected_unpaid_break_seconds: 1800, corrected_worked_seconds: 12_600)
          expect(correction.corrected_clocked_out_at).to eq(guam.parse("2026-12-06 13:00:00").utc)
          expect(correction.reason).to include("Worker change request", "Matches the count sheet.")
          expect(TimekeepingShiftChangeRequest.find(request_id)).to have_attributes(status: "approved", shift_correction_id: correction.id)
          expect(AuditLog.where(action: "timekeeping_shift_change_request#approve", record_id: request_id.to_i).count).to eq(1)
          expect(activity_changes("timekeeping_shift_change_request#approve")).to include("Status: Pending → Approved")
        end

        get "/api/v1/employee/clock/entry_changes", headers: worker_headers
        row = response.parsed_body["shifts"].find { |item| item["shift_id"] == shift_id }
        expect(row.dig("change_request", "status")).to eq("approved")
      end
    end

    # Dec 19 QA (WT2-A #5): a 31m 40s meal survives a time-only change to the second.
    it "keeps a 1900-second unpaid meal exact when an approved change only moves a time" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        worker_post("recoveries", { action_key: "cw-1900", recovery_kind: "completed_work", reason: "",
          clocked_in_at: "2026-12-06T09:00:00+10:00", clocked_out_at: "2026-12-06T14:00:00+10:00",
          breaks: [ { break_type: "unpaid_meal", started_at: "2026-12-06T11:00:00+10:00", ended_at: "2026-12-06T11:31:40+10:00", fully_relieved: true } ] })
        expect(response).to have_http_status(:created), response.body
        shift_id = response.parsed_body.dig("shift", "id")
        request_change!(shift_id, key: "chg-1900", from: "08:55", to: "14:00")
        expect(response).to have_http_status(:created), response.body
        request_id = response.parsed_body.dig("change_request", "id")

        get "/api/v1/admin/timekeeping_shift_change_requests", headers: staff_headers
        listed = response.parsed_body["requests"].sole
        expect(listed["requested_unpaid_break_seconds"]).to be_nil
        expect(listed.dig("original", "unpaid_break_seconds")).to eq(1900)

        post "/api/v1/admin/timekeeping_shift_change_requests/#{request_id}/approve",
          params: { action_key: "apply-1900", **review_tokens(shift_id) }.to_json, headers: staff_headers
        expect(response).to have_http_status(:ok), response.body
        in_tenant do
          expect(TimekeepingShiftCorrection.find_by!(shift_id: shift_id))
            .to have_attributes(corrected_unpaid_break_seconds: 1900, corrected_worked_seconds: (5 * 3600) + 300 - 1900)
        end
      end
    end

    # Dec 19 QA (WT2-A #1): the employee's Recent shifts kept the recorded
    # 2:12 PM start and 1h beside "Change approved".
    it "shows the approved change's times and hours in the worker's recent shifts, keeping the recorded punches" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        shift_id = log_work!("cw-effective", from: "14:12", to: "15:45")
        get "/api/v1/employee/clock", headers: worker_headers
        expect(response).to have_http_status(:ok), response.body
        before = response.parsed_body["recent_shifts"].find { |item| item["id"] == shift_id }
        expect(before["correction"]).to be_nil

        # Time only: the break is left out, so it stays exactly as recorded.
        request_change!(shift_id, key: "chg-effective", from: "14:05", to: "15:45")
        expect(response).to have_http_status(:created), response.body
        request_id = response.parsed_body.dig("change_request", "id")
        expect(response.parsed_body.dig("change_request", "requested_unpaid_break_seconds")).to be_nil

        post "/api/v1/admin/timekeeping_shift_change_requests/#{request_id}/approve",
          params: { action_key: "apply-effective", **review_tokens(shift_id) }.to_json, headers: staff_headers
        expect(response).to have_http_status(:ok), response.body

        get "/api/v1/employee/clock", headers: worker_headers
        expect(response).to have_http_status(:ok), response.body
        row = response.parsed_body["recent_shifts"].find { |item| item["id"] == shift_id }
        expect(Time.iso8601(row["clocked_in_at"])).to eq(guam.parse("2026-12-06 14:12:00"))
        expect(row["worked_seconds"]).to eq(5580)
        correction = row["correction"]
        expect(correction).to include("revision_number" => 1, "worked_seconds" => 6000, "unpaid_break_seconds" => 0,
          "clock_in_work_date" => "2026-12-06")
        expect(Time.iso8601(correction["clocked_in_at"])).to eq(guam.parse("2026-12-06 14:05:00"))
        expect(Time.iso8601(correction["clocked_out_at"])).to eq(guam.parse("2026-12-06 15:45:00"))
        expect(correction["clocked_in_at"]).to end_with("+10:00")
      end
    end

    # Dec 19 QA: logged work read "Saved" before anyone had approved it.
    it "tells the worker where each finished shift stands, and that it waits again once a correction outdates the decision" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        approved_id = log_work!("cw-status-a", from: "08:00", to: "10:00")
        denied_id = log_work!("cw-status-b", from: "11:00", to: "12:00")
        waiting_id = log_work!("cw-status-c", from: "13:00", to: "14:00")
        statuses = lambda do
          get "/api/v1/employee/clock", headers: worker_headers
          expect(response).to have_http_status(:ok), response.body
          response.parsed_body["recent_shifts"].to_h { |item| [ item["id"], item["review_status"] ] }
        end
        expect(statuses.call).to eq(approved_id => "pending", denied_id => "pending", waiting_id => "pending")

        { approved_id => "approved", denied_id => "denied" }.each do |shift_id, status|
          post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions",
            params: { action_key: "status-#{status}", review_status: status, reason: "Checked the log", **review_tokens(shift_id) }.to_json,
            headers: staff_headers
          expect(response).to have_http_status(:created), response.body
        end
        expect(statuses.call).to eq(approved_id => "approved", denied_id => "denied", waiting_id => "pending")

        post "/api/v1/admin/timekeeping_reviews/shifts/#{approved_id}/corrections",
          params: { action_key: "status-fix", corrected_clocked_in_at: "2026-12-06T08:00:00+10:00",
                    corrected_clocked_out_at: "2026-12-06T09:30:00+10:00", reason: "Badge log", **review_tokens(approved_id) }.to_json,
          headers: staff_headers
        expect(response).to have_http_status(:created), response.body
        expect(statuses.call).to eq(approved_id => "pending", denied_id => "denied", waiting_id => "pending")
      end
    end

    it "leaves the review status off a shift that is still open" do
      travel_to(guam.parse("2026-12-06 08:00:00")) do
        worker_post("in", { action_key: "status-open" })
        expect(response).to have_http_status(:created), response.body
        get "/api/v1/employee/clock", headers: worker_headers
        expect(response.parsed_body["recent_shifts"].first).not_to have_key("review_status")
      end
    end

    it "lets a client manager reject with a reason while the shift stays exactly as entered; client viewers are refused" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        shift_id = log_work!("cw-rej")
        request_change!(shift_id)
        request_id = response.parsed_body.dig("change_request", "id")
        before = in_tenant { TimekeepingShift.find(shift_id).attributes }

        get "/api/v1/client/timekeeping_shift_change_requests", headers: client_headers(client_viewer)
        expect(response).to have_http_status(:forbidden)
        post "/api/v1/client/timekeeping_shift_change_requests/#{request_id}/reject",
          params: { action_key: "rej-viewer", reason: "No" }.to_json, headers: client_headers(client_viewer)
        expect(response).to have_http_status(:forbidden)

        get "/api/v1/client/timekeeping_shift_change_requests", headers: client_headers(client_manager)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["requests"].map { |item| item["id"] }).to eq([ request_id ])

        post "/api/v1/client/timekeeping_shift_change_requests/#{request_id}/reject",
          params: { action_key: "rej-1", reason: "" }.to_json, headers: client_headers(client_manager)
        expect(response).to have_http_status(:unprocessable_content)
        post "/api/v1/client/timekeeping_shift_change_requests/#{request_id}/reject",
          params: { action_key: "rej-1", reason: "The schedule shows you left at noon." }.to_json, headers: client_headers(client_manager)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("change_request", "status")).to eq("rejected")

        tokens = review_tokens(shift_id)
        post "/api/v1/admin/timekeeping_shift_change_requests/#{request_id}/approve",
          params: { action_key: "apply-late", **tokens }.to_json, headers: staff_headers
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("change_request_decided")

        in_tenant do
          expect(TimekeepingShift.find(shift_id).attributes).to eq(before)
          expect(TimekeepingShiftCorrection.where(shift_id: shift_id)).to be_empty
          expect(TimekeepingShiftChangeRequest.find(request_id)).to have_attributes(status: "rejected", decided_by_user_id: client_manager.id,
            decision_reason: "The schedule shows you left at noon.")
        end

        get "/api/v1/employee/clock/entry_changes", headers: worker_headers
        row = response.parsed_body["shifts"].find { |item| item["shift_id"] == shift_id }
        expect(row["change_request"]).to include("status" => "rejected", "decision_reason" => "The schedule shows you left at noon.")
        expect(row["can_request_change"]).to be(true)
      end
    end

    it "refuses self-review and other organizations" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        shift_id = log_work!("cw-self")
        request_change!(shift_id)
        request_id = response.parsed_body.dig("change_request", "id")
        in_tenant do
          # The reviewer is also linked to this worker's employee record.
          EmployeeAccountLink.create!(user: admin, company: company, employee: employee, status: "revoked", revoked_at: 1.day.ago)
        end

        get "/api/v1/admin/timekeeping_shift_change_requests", headers: staff_headers
        expect(response.parsed_body["requests"]).to eq([])
        tokens = review_tokens(shift_id) rescue {} # rubocop:disable Style/RescueModifier
        post "/api/v1/admin/timekeeping_shift_change_requests/#{request_id}/approve",
          params: { action_key: "self-apply", expected_correction_revision: 0, expected_decision_number: 0,
                    expected_revision_token: tokens[:expected_revision_token] || "x" }.to_json, headers: staff_headers
        expect(response).to have_http_status(:forbidden)
        post "/api/v1/admin/timekeeping_shift_change_requests/#{request_id}/reject",
          params: { action_key: "self-reject", reason: "No" }.to_json, headers: staff_headers
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("self_review_forbidden")

        post "/api/v1/admin/timekeeping_shift_change_requests/#{request_id}/reject",
          params: { action_key: "cross-reject", reason: "No" }.to_json, headers: staff_headers(cross_admin, target: company)
        expect(response.status).to be_in([ 403, 404 ])
        post "/api/v1/admin/timekeeping_shift_change_requests/#{request_id}/reject",
          params: { action_key: "cross-reject-2", reason: "No" }.to_json, headers: staff_headers(cross_admin, target: other_company)
        expect(response.status).to be_in([ 403, 404 ])

        in_tenant { expect(TimekeepingShiftChangeRequest.find(request_id).status).to eq("pending") }
      end
    end
  end

  describe "reviewer decisions stay bound to what the reviewer saw (Gemini P1 #2, #3)" do
    def decide_shift!(shift_id, status, key)
      post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions",
        params: { action_key: key, review_status: status, reason: "Reviewed", **review_tokens(shift_id) }.to_json, headers: staff_headers
      expect(response).to have_http_status(:created), response.body
    end

    def approve_request(request_id, key, tokens, note: nil, headers: staff_headers, base: "admin")
      post "/api/v1/#{base}/timekeeping_shift_change_requests/#{request_id}/approve",
        params: { action_key: key, note: note, **tokens }.to_json, headers: headers
    end

    def listed_tokens(request_id)
      get "/api/v1/admin/timekeeping_shift_change_requests", headers: staff_headers
      revision = response.parsed_body["requests"].find { |row| row["id"] == request_id }.fetch("source_revision")
      { expected_correction_revision: revision["correction_revision"], expected_decision_number: revision["decision_number"],
        expected_revision_token: revision["revision_token"] }
    end

    def expect_untouched(shift_id, request_id, corrections: 0)
      in_tenant do
        expect(TimekeepingShiftCorrection.where(shift_id: shift_id).count).to eq(corrections)
        expect(TimekeepingShiftChangeRequest.find(request_id)).to have_attributes(status: "pending", decided_by_user_id: nil)
        expect(AuditLog.where(action: "timekeeping_shift_change_request#approve", record_id: request_id.to_i)).to be_empty
      end
    end

    it "lists the shift's revision and refuses an approval once the shift was approved or denied" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        %w[approved denied].each_with_index do |status, index|
          shift_id = log_work!("cw-decided-#{index}", from: "0#{index + 1}:00", to: "0#{index + 2}:00")
          request_change!(shift_id, key: "chg-decided-#{index}", from: "0#{index + 1}:00", to: "0#{index + 2}:30")
          request_id = response.parsed_body.dig("change_request", "id")
          expect(listed_tokens(request_id)).to eq(review_tokens(shift_id))

          decide_shift!(shift_id, status, "decide-#{index}")
          approve_request(request_id, "apply-decided-#{index}", review_tokens(shift_id))
          expect(response).to have_http_status(:conflict), response.body
          expect(response.parsed_body["code"]).to eq("shift_already_decided")
          expect_untouched(shift_id, request_id)
        end
      end
    end

    it "refuses an approval on a stale revision, or after another reviewer corrected the shift" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        shift_id = log_work!("cw-stale")
        request_change!(shift_id, key: "chg-stale")
        request_id = response.parsed_body.dig("change_request", "id")
        stale = listed_tokens(request_id)

        post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections",
          params: { action_key: "other-fix", corrected_clocked_in_at: "2026-12-06T09:00:00+10:00",
                    corrected_clocked_out_at: "2026-12-06T11:30:00+10:00", reason: "Badge log", **stale }.to_json, headers: staff_headers
        expect(response).to have_http_status(:created), response.body

        approve_request(request_id, "apply-stale", stale)
        expect(response).to have_http_status(:conflict), response.body
        expect_untouched(shift_id, request_id, corrections: 1)

        approve_request(request_id, "apply-fresh", listed_tokens(request_id))
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("stale_shift")
        expect_untouched(shift_id, request_id, corrections: 1)
      end
    end

    it "checks rights before looking anything up, and replays only the identical decision by the same reviewer" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        shift_id = log_work!("cw-replay")
        request_change!(shift_id, key: "chg-replay")
        request_id = response.parsed_body.dig("change_request", "id")

        # A client viewer gets the same 403 for a real request and one that doesn't exist.
        refusals = [ request_id, "999999999" ].map do |id|
          post "/api/v1/client/timekeeping_shift_change_requests/#{id}/reject",
            params: { action_key: "viewer-#{id}", reason: "No" }.to_json, headers: client_headers(client_viewer)
          [ response.status, response.parsed_body["code"] ]
        end
        expect(refusals.uniq).to eq([ [ 403, refusals.first.last ] ])

        post "/api/v1/client/timekeeping_shift_change_requests/#{request_id}/reject",
          params: { action_key: "rej-replay", reason: "You left at noon." }.to_json, headers: client_headers(client_manager)
        expect(response).to have_http_status(:ok), response.body
        post "/api/v1/client/timekeeping_shift_change_requests/#{request_id}/reject",
          params: { action_key: "rej-replay", reason: "You left at noon." }.to_json, headers: client_headers(client_manager)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        post "/api/v1/client/timekeeping_shift_change_requests/#{request_id}/reject",
          params: { action_key: "rej-replay", reason: "A different reason." }.to_json, headers: client_headers(client_manager)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("action_key_conflict")

        # Once the manager is demoted to viewer, the same retry is refused, not replayed.
        client_manager.update!(client_access_level: "viewer")
        post "/api/v1/client/timekeeping_shift_change_requests/#{request_id}/reject",
          params: { action_key: "rej-replay", reason: "You left at noon." }.to_json, headers: client_headers(client_manager)
        expect(response).to have_http_status(:forbidden)
        expect(response.headers["X-Idempotent-Replay"]).to be_nil
      end
    end

    it "refuses an approve note change on the same key, and a key reused across two workers' requests with 409, not 500" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        ana_shift = log_work!("cw-ana")
        request_change!(ana_shift, key: "chg-ana")
        ana_request = response.parsed_body.dig("change_request", "id")
        ben_shift = log_work!("cw-ben", user: coworker_user, employee_link: coworker_link)
        worker_post("entry_changes/change_requests", { action_key: "chg-ben", shift_id: ben_shift, reason: "Stayed late.",
          clocked_in_at: "2026-12-06T09:00:00+10:00", clocked_out_at: "2026-12-06T12:30:00+10:00" },
          user: coworker_user, employee_link: coworker_link)
        expect(response).to have_http_status(:created), response.body
        ben_request = response.parsed_body.dig("change_request", "id")

        tokens = listed_tokens(ana_request)
        approve_request(ana_request, "apply-shared", tokens, note: "Count sheet")
        expect(response).to have_http_status(:ok), response.body
        approve_request(ana_request, "apply-shared", tokens, note: "Count sheet")
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        approve_request(ana_request, "apply-shared", tokens, note: "Another note")
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("action_key_conflict")

        approve_request(ben_request, "apply-shared", listed_tokens(ben_request))
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("action_key_conflict")
        expect_untouched(ben_shift, ben_request)

        post "/api/v1/admin/timekeeping_shift_change_requests/#{ben_request}/reject",
          params: { action_key: "apply-shared", reason: "No" }.to_json, headers: staff_headers
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body["code"]).to eq("action_key_conflict")
        in_tenant { expect(TimekeepingShiftChangeRequest.find(ben_request).status).to eq("pending") }
      end
    end
  end

  describe "database guards" do
    def savepoint(&block)
      ActiveRecord::Base.transaction(requires_new: true, &block)
    end

    it "keeps withdrawn shifts and change requests append-only" do
      travel_to(guam.parse("2026-12-06 18:00:00")) do
        shift_id = log_work!("cw-db")
        request_change!(shift_id)
        request_id = response.parsed_body.dig("change_request", "id")
        in_tenant do
          request = TimekeepingShiftChangeRequest.find(request_id)
          expect { savepoint { request.update_column(:reason, "rewritten") } }.to raise_error(ActiveRecord::StatementInvalid, /can only be/)
          expect do
            savepoint do
              request.update_columns(status: "cancelled", decided_by_user_id: request.requested_by_user_id, decided_at: Time.current,
              decision_reason: "Changed my mind", decision_action_key: "db-guard-cancel", decision_fingerprint: "a" * 64,
              reason: "rewritten")
            end
          end.to raise_error(ActiveRecord::StatementInvalid, /cannot change/)
          expect { savepoint { request.delete } }.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)

          phone = TimekeepingShift.create!(company: company, clock_subject: TimekeepingClockSubject.find_by!(employee_id: employee.id),
            module_switch: CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY),
            status: "completed", entry_source: "phone", timezone: "Pacific/Guam", clocked_in_at: guam.parse("2026-12-04 08:00").utc,
            clocked_out_at: guam.parse("2026-12-04 09:00").utc, clock_in_work_date: Date.new(2026, 12, 4),
            clock_out_work_date: Date.new(2026, 12, 4), workweek_started_on: Date.new(2026, 11, 29), worked_seconds: 3600)
          expect { savepoint { phone.update_columns(status: "withdrawn", withdrawn_at: Time.current) } }.to raise_error(ActiveRecord::StatementInvalid)

          logged = TimekeepingShift.find(shift_id)
          expect { savepoint { logged.update_columns(status: "withdrawn", withdrawn_at: Time.current, worked_seconds: 60) } }
            .to raise_error(ActiveRecord::StatementInvalid, /nothing else about it can change/)
        end
      end
    end
  end
end
