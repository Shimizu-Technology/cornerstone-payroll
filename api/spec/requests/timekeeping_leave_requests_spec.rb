# frozen_string_literal: true

require "rails_helper"

# p3.05 (#878): worker leave requests (every type, Other with a description,
# full and part days), cancel and undo cancel, different-reviewer approve,
# decline with a reason, undo and change decision with append-only history,
# the self-review refusal, supervisor review-group scope, impersonation
# refusal, weekly schedule operations, and the rule that approved leave and a
# scheduled shift never overlap. No leave balance exists anywhere.
RSpec.describe "Timekeeping leave requests and team schedules", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let!(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Leave Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-leave-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-leave-demo" })
  end
  let!(:real_company) { create(:company, organization: organization, name: "Real Leave Client", payroll_environment: "live") }

  let(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_lv_admin")
  end
  let(:second_admin) do
    create(:user, role: :org_admin, organization: organization, company: company, name: "Otto Second", clerk_id: "user_lv_admin2")
  end
  let(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, name: "Sam Supervisor",
      email: "sam.lv@demo-clock.example", clerk_id: "user_lv_supervisor")
  end

  let(:employee_a) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz", employment_type: "hourly") }
  let(:employee_b) { create(:employee, company: company, department: nil, first_name: "Ben", last_name: "Santos", employment_type: "hourly") }
  let(:employee_s) { create(:employee, company: company, department: nil, first_name: "Sam", last_name: "Supervisor", employment_type: "hourly") }
  let(:worker_a) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz",
      email: "ana.lv@demo-clock.example", clerk_id: "user_lv_worker_a")
  end
  let(:worker_b) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ben Santos",
      email: "ben.lv@demo-clock.example", clerk_id: "user_lv_worker_b")
  end
  let!(:link_a) { EmployeeAccountLink.create!(user: worker_a, company: company, employee: employee_a, status: "active") }
  let!(:link_b) { EmployeeAccountLink.create!(user: worker_b, company: company, employee: employee_b, status: "active") }
  let!(:link_s) { EmployeeAccountLink.create!(user: supervisor, company: company, employee: employee_s, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = %w[ana ben sam].map { |name| "#{name}.lv@demo-clock.example" }.join(",")
    travel_to(guam.local(2026, 12, 6, 7, 30))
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

    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
      )
    end
    second_admin
    CompanyAssignment.create!(user: supervisor, company: company, granted_by: org_admin)
  end

  def headers_for(user, target_company: company, extra: {})
    {
      "X-Company-Id" => target_company.id.to_s,
      "X-Organization-Id" => target_company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json"
    }.merge(bearer(user.clerk_id)).merge(extra)
  end

  def worker_headers(user, link, **token_claims)
    bearer(user.clerk_id, **token_claims).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def request_leave(user, link, body)
    post "/api/v1/employee/leave_requests", params: body.to_json, headers: worker_headers(user, link)
    response.parsed_body
  end

  def staff_path(id, action) = "/api/v1/admin/timekeeping_leave_requests/#{id}/#{action}"
  def supervisor_path(id, action) = "/api/v1/supervisor/timekeeping_leave_requests/#{id}/#{action}"

  def staff_decide(user, id, action, body)
    post staff_path(id, action), params: body.to_json, headers: headers_for(user)
    response.parsed_body
  end

  def worker_list(user, link)
    get "/api/v1/employee/leave_requests", headers: worker_headers(user, link)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  # North: Ana and the supervisor's own employee record. South: Ben. The
  # supervisor reviews North only.
  def setup_team!
    ids = {}
    post "/api/v1/admin/timekeeping_assignments/sites", params: { name: "Harbor Yard", code: "HY" }.to_json, headers: headers_for(org_admin)
    ids[:site] = response.parsed_body.dig("site", "id")
    post "/api/v1/admin/timekeeping_assignments/work_categories", params: { name: "Kitchen", code: "KT" }.to_json, headers: headers_for(org_admin)
    ids[:category] = response.parsed_body.dig("work_category", "id")
    post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "North", code: "N" }.to_json, headers: headers_for(org_admin)
    ids[:north] = response.parsed_body.dig("review_group", "id")
    post "/api/v1/admin/timekeeping_assignments/review_groups", params: { name: "South", code: "S" }.to_json, headers: headers_for(org_admin)
    ids[:south] = response.parsed_body.dig("review_group", "id")
    { employee_a => ids[:north], employee_s => ids[:north], employee_b => ids[:south] }.each do |employee, group_id|
      put "/api/v1/admin/timekeeping_assignments/workers/#{employee.id}",
        params: { review_group_id: group_id, site_ids: [ ids[:site] ], primary_site_id: ids[:site], work_category_ids: [ ids[:category] ] }.to_json,
        headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
    end
    post "/api/v1/admin/timekeeping_assignments/review_groups/#{ids[:north]}/reviewers",
      params: { user_id: supervisor.id }.to_json, headers: headers_for(org_admin)
    expect(response).to have_http_status(:created), response.body
    ids
  end

  def schedule!(employee, dates, start_minutes: 540, end_minutes: 1020)
    post "/api/v1/admin/timekeeping_schedule_board/shifts",
      params: { employee_ids: [ employee.id ], work_dates: dates, start_time_minutes: start_minutes, end_time_minutes: end_minutes }.to_json,
      headers: headers_for(org_admin)
    response.parsed_body
  end

  describe "worker requests" do
    it "refuses a worker's first leave request with a short message, never the company's payroll list, while earlier payroll is unsealed" do
      # The guard exempts demo companies; this one stands in for a real company here.
      allow(Timekeeping::GoLiveGuard).to receive(:applies_to?).and_call_original
      allow(Timekeeping::GoLiveGuard).to receive(:applies_to?).with(have_attributes(id: company.id)).and_return(true)
      create(:pay_period, company: company, status: "committed", committed_at: Time.current, run_purpose: "regular",
        start_date: Date.new(2026, 11, 8), end_date: Date.new(2026, 11, 21), pay_date: Date.new(2026, 11, 27))

      body = request_leave(worker_a, link_a, { leave_type: "vacation", start_date: "2026-12-14", end_date: "2026-12-14" })
      expect(response).to have_http_status(:conflict), response.body
      expect(body["code"]).to eq("earlier_payroll_unsealed")
      expect(body["error"]).to eq(Timekeeping::GoLiveGuard::WORKER_MESSAGE)
      expect(response.body).not_to match(/Nov 27|2026-11-27|regular payroll|committed|pay run/i)
      expect(TenantScope.with_company(company.id) { TimekeepingClockSubject.where(employee_id: employee_a.id) }).to be_empty
    end

    it "accepts every leave type, requires a description for Other, supports part days and refuses overlaps" do
      %w[vacation sick personal unpaid bereavement].each_with_index do |type, index|
        day = (Date.new(2026, 12, 14) + (index * 2)).iso8601
        body = request_leave(worker_a, link_a, { leave_type: type, start_date: day, end_date: day, note: "#{type} day" })
        expect(response).to have_http_status(:created), response.body
        expect(body.dig("leave_request", "status")).to eq("pending")
        expect(body.dig("leave_request", "leave_type")).to eq(type)
      end

      request_leave(worker_a, link_a, { leave_type: "other", start_date: "2026-12-28" })
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("other_description_required")

      other = request_leave(worker_a, link_a, { leave_type: "other", other_description: "Jury duty", start_date: "2026-12-28", end_date: "2026-12-29" })
      expect(response).to have_http_status(:created), response.body
      expect(other.dig("leave_request", "other_description")).to eq("Jury duty")
      expect(other.dig("leave_request", "day_count")).to eq(2)

      part = request_leave(worker_a, link_a, {
        leave_type: "personal", start_date: "2026-12-31", partial_day: true, start_time_minutes: 780, end_time_minutes: 900
      })
      expect(response).to have_http_status(:created), response.body
      expect(part["leave_request"]).to include("partial_day" => true, "starts_at" => "2026-12-31T13:00:00+10:00", "ends_at" => "2026-12-31T15:00:00+10:00")

      request_leave(worker_a, link_a, { leave_type: "sick", start_date: "2026-12-31", partial_day: true, start_time_minutes: 840, end_time_minutes: 960 })
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("leave_overlap")

      request_leave(worker_a, link_a, { leave_type: "vacation", start_date: "2027-01-05", partial_day: true, start_time_minutes: 600, end_time_minutes: 540 })
      expect(response.parsed_body["code"]).to eq("invalid_end_time")
      request_leave(worker_a, link_a, { leave_type: "vacation", start_date: "2027-01-05", end_date: "2027-02-20" })
      expect(response.parsed_body["code"]).to eq("leave_too_long")
      request_leave(worker_a, link_a, { leave_type: "balance_hours", start_date: "2027-01-05" })
      expect(response.parsed_body["code"]).to eq("invalid_leave_type")

      list = worker_list(worker_a, link_a)
      expect(list["leave_types"].map { |type| type["key"] }).to eq(%w[vacation sick personal unpaid bereavement other])
      expect(list["requests"].length).to eq(7)
      expect(list["requests"].first["history"].map { |event| event["event_type"] }).to eq(%w[submitted])
      expect(list["requests"].first["history"].first["actor_label"]).to eq("You")
      # Availability only: no balance, accrual or pay field anywhere.
      expect(response.body).not_to match(/balance|accru|pay_rate|hourly_rate|pto_hours/i)
      expect(TenantScope.with_company(company.id) { AuditLog.where(company_id: company.id, action: "timekeeping_leave_request#submit").count }).to eq(7)
    end

    it "refuses a 1099 contractor's leave reads and writes but lets staff decide a request made before the change" do
      existing = request_leave(worker_a, link_a, { leave_type: "vacation", start_date: "2026-12-28" })
      existing_id = existing.dig("leave_request", "id")
      expect(existing_id).to be_present
      # A second request, cancelled while still W-2, so undo-cancel is in its window.
      cancelled_id = request_leave(worker_a, link_a, { leave_type: "personal", start_date: "2027-01-04" }).dig("leave_request", "id")
      post "/api/v1/employee/leave_requests/cancel", params: { id: cancelled_id, expected_version: 0 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("leave_request", "can_undo_cancel")).to be(true)
      TenantScope.with_company(company.id) { employee_a.update_columns(employment_type: "contractor") }
      status_of = ->(id) { TenantScope.with_company(company.id) { TimekeepingLeaveRequest.find(id).status } }
      count = -> { TenantScope.with_company(company.id) { TimekeepingLeaveRequest.where(company_id: company.id).count } }

      get "/api/v1/employee/leave_requests", headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:not_found)
      request_leave(worker_a, link_a, { leave_type: "sick", start_date: "2026-12-29" })
      expect(response).to have_http_status(:not_found)
      post "/api/v1/employee/leave_requests/cancel", params: { id: existing_id, expected_version: 0 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:not_found)
      post "/api/v1/employee/leave_requests/undo_cancel", params: { id: cancelled_id, expected_version: 1 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:not_found)
      expect(status_of.call(cancelled_id)).to eq("cancelled")
      expect(count.call).to eq(2)

      # The service refuses under lock too, even if a request got past the controller.
      allow_any_instance_of(Api::V1::EmployeePortal::LeaveRequestsController).to receive(:require_leave_access!).and_return(nil)
      allow(Timekeeping::LeaveRequests::NotFoundError).to receive(:new).and_call_original
      request_leave(worker_a, link_a, { leave_type: "sick", start_date: "2026-12-29" })
      expect(response).to have_http_status(:not_found)
      post "/api/v1/employee/leave_requests/cancel", params: { id: existing_id, expected_version: 0 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:not_found)
      post "/api/v1/employee/leave_requests/undo_cancel", params: { id: cancelled_id, expected_version: 1 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:not_found)
      expect(Timekeeping::LeaveRequests::NotFoundError).to have_received(:new).with("leave_unavailable", anything).exactly(3).times
      expect(status_of.call(cancelled_id)).to eq("cancelled")
      expect(status_of.call(existing_id)).to eq("pending")
      expect(count.call).to eq(2)
      # Restore the controller check, so the coworker below goes through it.
      allow_any_instance_of(Api::V1::EmployeePortal::LeaveRequestsController).to receive(:require_leave_access!).and_call_original

      # A W-2 coworker is unaffected, and staff can still clear the old request.
      request_leave(worker_b, link_b, { leave_type: "sick", start_date: "2026-12-29" })
      expect(response).to have_http_status(:created), response.body
      staff_decide(org_admin, existing_id, "decline", { expected_version: 0, reason: "Contractor, no leave" })
      expect(response).to have_http_status(:ok), response.body
    end

    it "cancels a waiting request, undoes the cancellation inside the window and refuses it afterwards" do
      body = request_leave(worker_a, link_a, { leave_type: "vacation", start_date: "2026-12-21", end_date: "2026-12-22" })
      id = body.dig("leave_request", "id")

      post "/api/v1/employee/leave_requests/cancel", params: { id: id, expected_version: 5 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("leave_request_changed")

      post "/api/v1/employee/leave_requests/cancel", params: { id: id, expected_version: 0 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok), response.body
      cancelled = response.parsed_body["leave_request"]
      expect(cancelled).to include("status" => "cancelled", "can_undo_cancel" => true, "can_cancel" => false)
      expect(cancelled["undo_cancel_until"]).to be_present

      # Another worker cannot touch it.
      post "/api/v1/employee/leave_requests/undo_cancel", params: { id: id, expected_version: 1 }.to_json, headers: worker_headers(worker_b, link_b)
      expect(response).to have_http_status(:not_found)

      post "/api/v1/employee/leave_requests/undo_cancel", params: { id: id, expected_version: 1 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok), response.body
      restored = response.parsed_body["leave_request"]
      expect(restored).to include("status" => "pending", "version" => 2)
      expect(restored["history"].map { |event| event["event_type"] }).to eq(%w[submitted cancelled cancellation_undone])

      post "/api/v1/employee/leave_requests/cancel", params: { id: id, expected_version: 2 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok)
      travel 16.minutes
      post "/api/v1/employee/leave_requests/undo_cancel", params: { id: id, expected_version: 3 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("undo_cancel_unavailable")

      # A decided request is not the worker's to cancel.
      decided = request_leave(worker_a, link_a, { leave_type: "sick", start_date: "2026-12-23" })
      decided_id = decided.dig("leave_request", "id")
      staff_decide(org_admin, decided_id, "approve", { expected_version: 0 })
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/employee/leave_requests/cancel", params: { id: decided_id, expected_version: 1 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("leave_request_not_cancellable")

      # Undoing a cancellation never revives an overlap with a newer request.
      overlap = request_leave(worker_a, link_a, { leave_type: "vacation", start_date: "2027-01-04" })
      overlap_id = overlap.dig("leave_request", "id")
      post "/api/v1/employee/leave_requests/cancel", params: { id: overlap_id, expected_version: 0 }.to_json, headers: worker_headers(worker_a, link_a)
      request_leave(worker_a, link_a, { leave_type: "personal", start_date: "2027-01-04" })
      expect(response).to have_http_status(:created)
      post "/api/v1/employee/leave_requests/undo_cancel", params: { id: overlap_id, expected_version: 1 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("leave_overlap")
    end
  end

  describe "reviewer decisions" do
    it "approves, declines with a reason, undoes its own first decision and changes decisions with full history" do
      first = request_leave(worker_a, link_a, { leave_type: "vacation", start_date: "2026-12-21", end_date: "2026-12-23" }).dig("leave_request", "id")
      second = request_leave(worker_a, link_a, { leave_type: "personal", start_date: "2026-12-28" }).dig("leave_request", "id")

      get "/api/v1/admin/timekeeping_leave_requests", headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      row = response.parsed_body["requests"].find { |item| item["id"] == first }
      expect(row).to include("can_decide" => true, "self_review_blocked" => false)
      expect(row.dig("employee", "full_name")).to eq("Ana Cruz")

      staff_decide(org_admin, first, "approve", { expected_version: 0, reason: "Coverage arranged" })
      expect(response).to have_http_status(:ok), response.body
      approved = response.parsed_body["leave_request"]
      expect(approved).to include("status" => "approved", "version" => 1, "can_undo_decision" => true, "decided_by_name" => "Rosa Admin")

      # A stale version never applies a second decision.
      staff_decide(second_admin, first, "approve", { expected_version: 0 })
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("leave_request_changed")

      staff_decide(org_admin, second, "decline", { expected_version: 0, reason: "  " })
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("reason_required")
      staff_decide(org_admin, second, "decline", { expected_version: 0, reason: "Inventory count that day" })
      expect(response).to have_http_status(:ok)

      # Undo is only for the deciding reviewer, inside the window.
      staff_decide(second_admin, first, "undo_decision", { expected_version: 1 })
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("undo_unavailable")
      staff_decide(org_admin, first, "undo_decision", { expected_version: 1 })
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("leave_request", "status")).to eq("pending")

      # Only the first decision is reason-free to undo: approving again after an undo is not.
      staff_decide(org_admin, first, "approve", { expected_version: 2 })
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("leave_request", "can_undo_decision")).to be(false)
      staff_decide(org_admin, first, "undo_decision", { expected_version: 3 })
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("undo_unavailable")
      travel 16.minutes

      # Change decision needs a reason and a different decision, from anyone authorized.
      staff_decide(second_admin, first, "change_decision", { expected_version: 3, to_status: "declined" })
      expect(response.parsed_body["code"]).to eq("reason_required")
      staff_decide(second_admin, first, "change_decision", { expected_version: 3, to_status: "approved", reason: "Same" })
      expect(response.parsed_body["code"]).to eq("same_decision")
      staff_decide(second_admin, first, "change_decision", { expected_version: 3, to_status: "declined", reason: "Holiday rush staffing" })
      expect(response).to have_http_status(:ok), response.body
      changed = response.parsed_body["leave_request"]
      expect(changed).to include("status" => "declined", "decision_reason" => "Holiday rush staffing", "can_undo_decision" => false)
      staff_decide(second_admin, first, "undo_decision", { expected_version: 4 })
      expect(response.parsed_body["code"]).to eq("undo_unavailable")
      staff_decide(org_admin, first, "change_decision", { expected_version: 4, to_status: "pending", reason: "Reconsider after rush" })
      expect(response).to have_http_status(:ok)

      history = response.parsed_body.dig("leave_request", "history")
      expect(history.map { |event| [ event["event_type"], event["from_status"], event["to_status"], event["actor_label"] ] }).to eq([
        [ "submitted", nil, "pending", "Ana Cruz" ],
        [ "approved", "pending", "approved", "Rosa Admin" ],
        [ "decision_undone", "approved", "pending", "Rosa Admin" ],
        [ "approved", "pending", "approved", "Rosa Admin" ],
        [ "decision_changed", "approved", "declined", "Otto Second" ],
        [ "decision_changed", "declined", "pending", "Rosa Admin" ]
      ])
      expect(history[1]["reason"]).to eq("Coverage arranged")
      expect(history[4]["reason"]).to eq("Holiday rush staffing")

      # The worker sees every decision, the decline reason and who decided.
      list = worker_list(worker_a, link_a)
      declined = list["requests"].find { |item| item["id"] == second }
      expect(declined).to include("status" => "declined", "status_label" => "Declined", "decision_reason" => "Inventory count that day",
        "decided_by_name" => "Rosa Admin", "can_cancel" => false)
      expect(list["requests"].find { |item| item["id"] == first }["history"].length).to eq(6)

      events = TenantScope.with_company(company.id) { TimekeepingLeaveRequestEvent.where(leave_request_id: first).order(:version).to_a }
      expect(events.map(&:version)).to eq([ 0, 1, 2, 3, 4, 5 ])
      expect(events.first).to be_readonly
    end

    it "still allows the reason-free undo on a first decision after the worker cancelled and restored the request" do
      id = request_leave(worker_a, link_a, { leave_type: "vacation", start_date: "2026-12-21" }).dig("leave_request", "id")
      post "/api/v1/employee/leave_requests/cancel", params: { id: id, expected_version: 0 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok), response.body
      post "/api/v1/employee/leave_requests/undo_cancel", params: { id: id, expected_version: 1 }.to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok), response.body

      staff_decide(org_admin, id, "approve", { expected_version: 2 })
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("leave_request", "can_undo_decision")).to be(true)
      staff_decide(org_admin, id, "undo_decision", { expected_version: 3 })
      expect(response).to have_http_status(:ok), response.body
    end

    it "refuses a NUL byte in a note, an Other description or a reviewer reason with a validation error" do
      body = { leave_type: "vacation", start_date: "2026-12-21" }
      post "/api/v1/employee/leave_requests", params: body.merge(note: "Back\u0000soon").to_json, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_note")
      post "/api/v1/employee/leave_requests", params: { leave_type: "other", other_description: "Jury\u0000duty", start_date: "2026-12-21" }.to_json,
        headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("other_description_required")

      id = request_leave(worker_a, link_a, body).dig("leave_request", "id")
      staff_decide(org_admin, id, "decline", { expected_version: 0, reason: "No\u0000way" })
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("reason_required")
      staff_decide(org_admin, id, "approve", { expected_version: 0, reason: "Fi\u0000ne" })
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_reason")
      expect(TenantScope.with_company(company.id) { TimekeepingLeaveRequest.where(id: id).pick(:status) }).to eq("pending")
    end

    it "never lets a worker decide their own request, by service or by database" do
      setup_team!
      own = request_leave(supervisor, link_s, { leave_type: "sick", start_date: "2026-12-15" })
      expect(response).to have_http_status(:created), response.body
      own_id = own.dig("leave_request", "id")

      get "/api/v1/supervisor/timekeeping_leave_requests", headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok), response.body
      own_row = response.parsed_body["requests"].find { |item| item["id"] == own_id }
      expect(own_row).to include("self_review_blocked" => true, "can_decide" => false)

      %w[approve decline].each do |action|
        post supervisor_path(own_id, action), params: { expected_version: 0, reason: "Mine" }.to_json, headers: headers_for(supervisor)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("self_review_forbidden")
      end

      staff_decide(org_admin, own_id, "approve", { expected_version: 0 })
      expect(response).to have_http_status(:ok)

      post supervisor_path(own_id, "change_decision"), params: { expected_version: 1, to_status: "declined", reason: "Undo mine" }.to_json,
        headers: headers_for(supervisor)
      expect(response.parsed_body["code"]).to eq("self_review_forbidden")

      # The database refuses a self decision even without the service.
      TenantScope.with_company(company.id) do
        request = TimekeepingLeaveRequest.find(own_id)
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            request.update_columns(status: "pending", version: 2, decided_at: nil, decided_by_user_id: nil, decision_reason: nil)
            TimekeepingLeaveRequestEvent.create!(company: company, leave_request: request, version: 2, event_type: "decision_changed",
              from_status: "approved", to_status: "pending", actor_user: supervisor, actor_role: "reviewer", reason: "Self", created_at: Time.current)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /cannot decide their own leave request/)
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            request.update_columns(status: "declined", version: 2, decided_by_user_id: supervisor.id, decision_reason: "Self")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /tk_leave_requests_self_decision_check/)
      end
    end

    it "scopes a supervisor to its review groups and shows no pay data" do
      setup_team!
      ana = request_leave(worker_a, link_a, { leave_type: "vacation", start_date: "2026-12-16" }).dig("leave_request", "id")
      ben = request_leave(worker_b, link_b, { leave_type: "vacation", start_date: "2026-12-16" }).dig("leave_request", "id")

      get "/api/v1/supervisor/timekeeping_leave_requests", headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["supervisor_view"]).to be(true)
      expect(body["can_resolve_schedule_conflicts"]).to be(false)
      expect(body["requests"].map { |item| item["id"] }).to eq([ ana ])
      expect(response.body).not_to match(/pay_rate|hourly_rate|wage|salary|gross|net_pay|ssn|pay_basis|routing|account_number/i)

      post supervisor_path(ben, "approve"), params: { expected_version: 0 }.to_json, headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

      post supervisor_path(ana, "approve"), params: { expected_version: 0 }.to_json, headers: headers_for(supervisor)
      expect(response).to have_http_status(:ok), response.body
      expect(response.body).not_to match(/pay_rate|hourly_rate|wage|salary|pay_basis/i)

      # Staff paths stay closed to a supervisor; schedule writes too.
      get "/api/v1/admin/timekeeping_leave_requests", headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)
      post "/api/v1/admin/timekeeping_schedule_board/copy_week", params: {}.to_json, headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)
    end

    it "refuses every mutation from Clerk Sign in as or View As sessions" do
      setup_team!
      id = request_leave(worker_a, link_a, { leave_type: "vacation", start_date: "2026-12-17" }).dig("leave_request", "id")
      act = { "act" => { "sub" => "user_support_agent" } }

      %w[approve decline undo_decision change_decision].each do |action|
        post staff_path(id, action), params: { expected_version: 0, reason: "x", to_status: "declined" }.to_json,
          headers: headers_for(org_admin).merge("Authorization" => "Bearer #{clerk_token(org_admin.clerk_id, **act.symbolize_keys)}")
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("view_as_read_only")
      end
      post supervisor_path(id, "approve"), params: { expected_version: 0 }.to_json,
        headers: headers_for(supervisor).merge("Authorization" => "Bearer #{clerk_token(supervisor.clerk_id, **act.symbolize_keys)}")
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/employee/leave_requests", params: { leave_type: "sick", start_date: "2026-12-18" }.to_json,
        headers: worker_headers(worker_a, link_a, **act.symbolize_keys)
      expect(response).to have_http_status(:not_found)
      post "/api/v1/employee/leave_requests/cancel", params: { id: id, expected_version: 0 }.to_json,
        headers: worker_headers(worker_a, link_a, **act.symbolize_keys)
      expect(response).to have_http_status(:not_found)

      %w[copy_week shifts/1/replace presets/suggested].each do |path|
        post "/api/v1/admin/timekeeping_schedule_board/#{path}", params: {}.to_json,
          headers: headers_for(org_admin).merge("Authorization" => "Bearer #{clerk_token(org_admin.clerk_id, **act.symbolize_keys)}")
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("view_as_read_only")
      end

      expect(TenantScope.with_company(company.id) { TimekeepingLeaveRequest.find(id).status }).to eq("pending")
    end
  end

  describe "approved leave and scheduled shifts never overlap" do
    it "refuses to approve over a scheduled shift until a schedule manager confirms clearing exactly those shifts" do
      setup_team!
      shift_ids = schedule!(employee_a, %w[2026-12-21 2026-12-22])["scheduled_shifts"].map { |shift| shift["id"] }
      expect(response).to have_http_status(:created), response.body
      id = request_leave(worker_a, link_a, { leave_type: "vacation", start_date: "2026-12-21", end_date: "2026-12-22" }).dig("leave_request", "id")

      get "/api/v1/admin/timekeeping_leave_requests", headers: headers_for(org_admin)
      row = response.parsed_body["requests"].find { |item| item["id"] == id }
      expect(row["schedule_conflicts"].map { |shift| shift["id"] }).to eq(shift_ids)

      staff_decide(org_admin, id, "approve", { expected_version: 0 })
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("leave_schedule_conflict")
      expect(response.parsed_body["conflicts"].map { |shift| shift["id"] }).to eq(shift_ids)
      expect(response.parsed_body["can_resolve"]).to be(true)

      # A supervisor may approve leave but cannot clear the schedule.
      post supervisor_path(id, "approve"), params: { expected_version: 0, resolve_conflicting_shift_ids: shift_ids }.to_json,
        headers: headers_for(supervisor)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("schedule_change_unauthorized")

      staff_decide(org_admin, id, "approve", { expected_version: 0, resolve_conflicting_shift_ids: [ shift_ids.first ] })
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("leave_schedule_conflict_changed")

      staff_decide(org_admin, id, "approve", { expected_version: 0, resolve_conflicting_shift_ids: shift_ids.reverse })
      expect(response).to have_http_status(:ok), response.body
      approved = response.parsed_body["leave_request"]
      expect(approved["status"]).to eq("approved")
      expect(approved["history"].last).to include("event_type" => "approved", "cleared_shift_count" => 2)

      TenantScope.with_company(company.id) do
        cleared = TimekeepingScheduledShift.where(id: shift_ids).to_a
        expect(cleared).to all(have_attributes(status: "cleared", clear_reason: "Cleared for approved leave request ##{id}"))
        expect(TimekeepingLeaveRequestEvent.where(leave_request_id: id).order(:version).last.cleared_scheduled_shift_ids).to match_array(shift_ids)
        expect(AuditLog.where(action: "timekeeping_scheduled_shift#clear_for_leave", company_id: company.id).count).to eq(1)
      end

      # Scheduling over approved leave is refused, alone or in bulk.
      schedule!(employee_a, %w[2026-12-22])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("approved_leave_conflict")
      expect(response.parsed_body["conflicts"].first).to include("employee_id" => employee_a.id, "leave_request_id" => id)
      post "/api/v1/admin/timekeeping_schedule_board/shifts",
        params: { employee_ids: [ employee_a.id, employee_b.id ], work_dates: %w[2026-12-23 2026-12-22], start_time_minutes: 540, end_time_minutes: 1020 }.to_json,
        headers: headers_for(org_admin)
      expect(response.parsed_body["code"]).to eq("approved_leave_conflict")
      expect(TenantScope.with_company(company.id) { TimekeepingScheduledShift.scheduled.where(company_id: company.id).count }).to eq(0)

      # The board shows the leave so schedulers see why.
      get "/api/v1/admin/timekeeping_schedule_board", params: { week_start: "2026-12-20" }, headers: headers_for(org_admin)
      ana_row = response.parsed_body["workers"].find { |worker| worker["employee_id"] == employee_a.id }
      expect(ana_row["leave"].first).to include("id" => id, "status" => "approved", "leave_type_label" => "Vacation")

      # Changing the decision away from approved frees the days again.
      staff_decide(second_admin, id, "change_decision", { expected_version: 1, to_status: "declined", reason: "Needed for inventory" })
      expect(response).to have_http_status(:ok)
      schedule!(employee_a, %w[2026-12-22])
      expect(response).to have_http_status(:created)

      # Changing it back to approved goes through the same conflict check.
      staff_decide(second_admin, id, "change_decision", { expected_version: 2, to_status: "approved", reason: "Inventory moved" })
      expect(response.parsed_body["code"]).to eq("leave_schedule_conflict")
    end

    it "never clears a conflicting shift that already has recorded work" do
      ids = setup_team!
      shift_id = schedule!(employee_a, %w[2026-12-06], start_minutes: 480, end_minutes: 1020)["scheduled_shifts"].first["id"]
      travel_to(guam.local(2026, 12, 6, 7, 58)) do
        post "/api/v1/employee/clock/in", params: { action_key: "lv-in", site_id: ids[:site], work_category_id: ids[:category] }.to_json,
          headers: worker_headers(worker_a, link_a)
        expect(response).to have_http_status(:created), response.body
      end
      travel_to(guam.local(2026, 12, 6, 9, 0))
      id = request_leave(worker_a, link_a, { leave_type: "sick", start_date: "2026-12-06", partial_day: true, start_time_minutes: 720, end_time_minutes: 1020 })
        .dig("leave_request", "id")
      expect(response).to have_http_status(:created), response.body

      staff_decide(org_admin, id, "approve", { expected_version: 0, resolve_conflicting_shift_ids: [ shift_id ] })
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("leave_conflicts_worked_shift")
      expect(response.parsed_body["conflicts"].first).to include("id" => shift_id, "worked" => true)
      expect(TenantScope.with_company(company.id) { TimekeepingScheduledShift.find(shift_id).status }).to eq("scheduled")
    end

    it "is enforced by the database in both directions" do
      setup_team!
      id = request_leave(worker_a, link_a, { leave_type: "vacation", start_date: "2026-12-24" }).dig("leave_request", "id")
      staff_decide(org_admin, id, "approve", { expected_version: 0 })
      expect(response).to have_http_status(:ok)
      shift_id = schedule!(employee_b, %w[2026-12-24])["scheduled_shifts"].first["id"]

      TenantScope.with_company(company.id) do
        subject_a = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_a.id)
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            TimekeepingScheduledShift.create!(company: company, clock_subject: subject_a, employee: employee_a, work_date: Date.new(2026, 12, 24),
              starts_at: guam.local(2026, 12, 24, 9), ends_at: guam.local(2026, 12, 24, 17), status: "scheduled", created_by_user: org_admin)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /Approved leave conflicts with this scheduled shift/)

        b_request = nil
        ApplicationRecord.transaction(requires_new: true) do
          subject_b = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee_b.id)
          b_request = TimekeepingLeaveRequest.create!(company: company, clock_subject: subject_b, employee: employee_b, requested_by_user: worker_b,
            leave_type: "sick", start_date: Date.new(2026, 12, 24), end_date: Date.new(2026, 12, 24),
            starts_at: guam.local(2026, 12, 24), ends_at: guam.local(2026, 12, 25), status: "pending", version: 0)
          TimekeepingLeaveRequestEvent.create!(company: company, leave_request: b_request, version: 0, event_type: "submitted", to_status: "pending",
            actor_user: worker_b, actor_role: "worker", created_at: Time.current)
        end
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            b_request.update_columns(status: "approved", version: 1, decided_at: Time.current, decided_by_user_id: org_admin.id)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /Approved leave conflicts with a scheduled shift/)
        expect(TimekeepingScheduledShift.find(shift_id).status).to eq("scheduled")
      end
    end
  end

  describe "weekly schedule operations" do
    it "adds suggested presets once, fills a week from a preset, copies a week, edits a day and clears a day" do
      post "/api/v1/admin/timekeeping_schedule_board/presets/suggested", params: {}.to_json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["presets"].map { |preset| preset["name"] }).to eq(%w[Morning Mid Closing])
      post "/api/v1/admin/timekeeping_schedule_board/presets/suggested", params: {}.to_json, headers: headers_for(org_admin)
      expect(response.parsed_body["presets"]).to eq([])
      expect(response.parsed_body["skipped_names"]).to eq(%w[Morning Mid Closing])

      get "/api/v1/admin/timekeeping_schedule_board", params: { week_start: "2026-12-06" }, headers: headers_for(org_admin)
      presets = response.parsed_body["presets"].index_by { |preset| preset["name"] }
      expect(response.parsed_body["suggested_presets"].length).to eq(3)

      week = (Date.new(2026, 12, 7)..Date.new(2026, 12, 11)).map(&:iso8601)
      post "/api/v1/admin/timekeeping_schedule_board/shifts",
        params: { employee_ids: [ employee_a.id, employee_b.id ], work_dates: week, preset_id: presets["Morning"]["id"] }.to_json,
        headers: headers_for(org_admin)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["scheduled_shifts"].length).to eq(10)

      # Ana has approved leave on the 15th of the next week.
      leave_id = request_leave(worker_a, link_a, { leave_type: "vacation", start_date: "2026-12-15" }).dig("leave_request", "id")
      staff_decide(org_admin, leave_id, "approve", { expected_version: 0 })
      expect(response).to have_http_status(:ok)

      copy = { source_week_start: "2026-12-06", target_week_start: "2026-12-13", expected_count: 9 }
      post "/api/v1/admin/timekeeping_schedule_board/copy_week", params: copy.to_json, headers: headers_for(org_admin)
      expect(response.parsed_body["code"]).to eq("copy_week_changed")
      post "/api/v1/admin/timekeeping_schedule_board/copy_week", params: copy.merge(expected_count: 10).to_json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("copy_week_conflicts")
      expect(response.parsed_body["conflicts"]).to contain_exactly(include("employee_id" => employee_a.id, "work_date" => "2026-12-15", "reason" => "approved_leave"))
      expect(response.parsed_body["copyable_count"]).to eq(9)

      post "/api/v1/admin/timekeeping_schedule_board/copy_week", params: copy.merge(expected_count: 10, skip_conflicts: true).to_json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["created_count"]).to eq(9)
      copied = response.parsed_body["scheduled_shifts"]
      expect(copied.map { |shift| shift["starts_at"] }).to all(end_with("T06:00:00+10:00"))
      expect(copied.map { |shift| shift["preset_id"] }.uniq).to eq([ presets["Morning"]["id"] ])

      # Edit one day: replace Ben's Monday shift with Closing.
      ben_monday = copied.find { |shift| shift["employee_id"] == employee_b.id && shift["work_date"] == "2026-12-14" }
      post "/api/v1/admin/timekeeping_schedule_board/shifts/#{ben_monday['id']}/replace",
        params: { preset_id: presets["Closing"]["id"], reason: "Swapped to close" }.to_json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("scheduled_shift", "starts_at")).to eq("2026-12-14T14:00:00+10:00")
      expect(response.parsed_body.dig("cleared_scheduled_shift", "status")).to eq("cleared")

      # Clear one day only, confirming the exact shifts to be cleared that day.
      get "/api/v1/admin/timekeeping_schedule_board", params: { week_start: "2026-12-13" }, headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
      day_ids = response.parsed_body["workers"].flat_map { |worker| worker["shifts"] }
        .select { |shift| shift["work_date"] == "2026-12-16" && shift["status"] == "scheduled" && !shift["worked"] }
        .map { |shift| shift["id"] }.sort
      expect(day_ids.length).to eq(2)
      post "/api/v1/admin/timekeeping_schedule_board/clear_week",
        params: { week_start: "2026-12-13", work_date: "2026-12-16", reason: "Store closed", expected_count: 2, expected_clearable_shift_ids: day_ids }.to_json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["cleared_count"]).to eq(2)
      post "/api/v1/admin/timekeeping_schedule_board/clear_week",
        params: { week_start: "2026-12-13", work_date: "2026-12-26", reason: "Wrong week", expected_count: 0, expected_clearable_shift_ids: [] }.to_json, headers: headers_for(org_admin)
      expect(response.parsed_body["code"]).to eq("invalid_work_date")

      TenantScope.with_company(company.id) do
        expect(AuditLog.where(company_id: company.id, action: %w[timekeeping_scheduled_shift#copy_week timekeeping_scheduled_shift#replace]).count).to eq(2)
      end
    end
  end

  describe "copy_week split-shift precision" do
    it "flags only the conflicting shift in a split-shift day and copies the non-conflicting sibling cleanly" do
      # Source day: Ana has two non-overlapping shifts on 2026-12-07.
      src_morning = schedule!(employee_a, %w[2026-12-07], start_minutes: 360, end_minutes: 840)
      expect(response).to have_http_status(:created), response.body
      src_afternoon = schedule!(employee_a, %w[2026-12-07], start_minutes: 900, end_minutes: 1200)
      expect(response).to have_http_status(:created), response.body
      src_morning_id = src_morning["scheduled_shifts"].first["id"]

      # Target week pre-occupies the morning slot for Ana on 2026-12-14.
      schedule!(employee_a, %w[2026-12-14], start_minutes: 360, end_minutes: 840)
      expect(response).to have_http_status(:created), response.body

      copy = { source_week_start: "2026-12-06", target_week_start: "2026-12-13", expected_count: 2 }
      post "/api/v1/admin/timekeeping_schedule_board/copy_week", params: copy.to_json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("copy_week_conflicts")
      # Only the morning source shift is flagged — not the afternoon.
      expect(response.parsed_body["conflicts"]).to contain_exactly(
        include("source_scheduled_shift_id" => src_morning_id, "employee_id" => employee_a.id, "work_date" => "2026-12-14", "reason" => "existing_shift")
      )
      expect(response.parsed_body["copyable_count"]).to eq(1)

      # With skip_conflicts: only the afternoon shift is created.
      post "/api/v1/admin/timekeeping_schedule_board/copy_week",
        params: copy.merge(skip_conflicts: true).to_json, headers: headers_for(org_admin)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["created_count"]).to eq(1)
      copied_starts = response.parsed_body["scheduled_shifts"].map { |s| s["starts_at"] }
      expect(copied_starts).to all(end_with("T15:00:00+10:00"))
    end
  end

  describe "worker visibility" do
    it "shows approved leave on My Schedule next to scheduled shifts" do
      schedule!(employee_a, %w[2026-12-14])
      leave_id = request_leave(worker_a, link_a, { leave_type: "personal", start_date: "2026-12-16", end_date: "2026-12-17" }).dig("leave_request", "id")
      staff_decide(org_admin, leave_id, "approve", { expected_version: 0 })
      pending_id = request_leave(worker_a, link_a, { leave_type: "sick", start_date: "2026-12-18" }).dig("leave_request", "id")

      get "/api/v1/employee/schedule", params: { week_start: "2026-12-13" }, headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok), response.body
      days = response.parsed_body.dig("my_schedule", "days").index_by { |day| day["date"] }
      expect(days["2026-12-14"]["shifts"].length).to eq(1)
      expect(days["2026-12-16"]["approved_leave"].map { |leave| leave["id"] }).to eq([ leave_id ])
      expect(days["2026-12-17"]["approved_leave"].map { |leave| leave["id"] }).to eq([ leave_id ])
      expect(days["2026-12-18"]["approved_leave"]).to eq([])

      list = worker_list(worker_a, link_a)
      expect(list["requests"].map { |item| [ item["id"], item["status"] ] }).to contain_exactly([ leave_id, "approved" ], [ pending_id, "pending" ])

      # Another worker never sees Ana's requests.
      expect(worker_list(worker_b, link_b)["requests"]).to eq([])
    end
  end

  describe "dark merge" do
    # Phone clock is generally available (#1308): a real company opens it through
    # the go-live gates (wording approval, confirmed workweek, readiness results).
    # Leave requests stay demo-only on their own.
    def open_phone_clock_for_real_company!
      claims = { "sub" => "user_lv_admin", "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
      readiness = ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" }
      TenantScope.with_company(real_company.id) do
        Timekeeping::PolicySettings.record_wording_approval!(company: real_company, actor: org_admin, note: "Client approved the wording",
          expected_version: Timekeeping::PolicySettings.for(real_company).version,
          expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
        CompanyWorkweek.create!(
          company: real_company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
          effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
        )
        ModuleSwitch.turn_on!(real_company, ModuleSwitch::PHONE_CLOCK_KEY, actor: org_admin, expected_id: nil, checks: readiness, session_claims: claims)
      end
      expect(real_company.demo?).to be(false)
      expect(ModuleSwitch.on?(real_company, Timekeeping::PhoneClock::SWITCH_KEY)).to be(true)
    end

    it "stays 404 for a real company whose phone clock is open, and says so in the context payloads and the guide" do
      open_phone_clock_for_real_company!
      real_employee = create(:employee, company: real_company, department: nil, first_name: "Ria", last_name: "Real")
      real_worker = create(:user, role: :portal_employee, organization: organization, company: real_company, clerk_id: "user_lv_real_ga")
      real_link = EmployeeAccountLink.create!(user: real_worker, company: real_company, employee: real_employee, status: "active")
      enable_employee_app!(real_company)
      real_sup = create(:user, role: :time_supervisor, organization: organization, company: real_company,
        email: "real-ga-sup-#{SecureRandom.hex(4)}@example.com", clerk_id: "user_lv_real_ga_sup")
      CompanyAssignment.new(user: real_sup, company: real_company, granted_by: org_admin).save!(validate: false)

      expect(Timekeeping::LeaveRequests.available?(real_company)).to be(false)
      expect(Timekeeping::LeaveRequests.available?(company)).to be(true)

      get "/api/v1/employee/leave_requests", headers: worker_headers(real_worker, real_link)
      expect(response).to have_http_status(:not_found)
      post "/api/v1/employee/leave_requests", params: { leave_type: "sick", start_date: "2026-12-18" }.to_json, headers: worker_headers(real_worker, real_link)
      expect(response).to have_http_status(:not_found)
      post "/api/v1/employee/leave_requests/cancel", params: { id: 1, expected_version: 0 }.to_json, headers: worker_headers(real_worker, real_link)
      expect(response).to have_http_status(:not_found)

      get "/api/v1/admin/timekeeping_leave_requests", headers: headers_for(org_admin, target_company: real_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
      post staff_path(1, "approve"), params: { expected_version: 0 }.to_json, headers: headers_for(org_admin, target_company: real_company)
      expect(response).to have_http_status(:not_found)

      get "/api/v1/supervisor/timekeeping_leave_requests", headers: headers_for(real_sup, target_company: real_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
      post supervisor_path(1, "approve"), params: { expected_version: 0 }.to_json, headers: headers_for(real_sup, target_company: real_company)
      expect(response).to have_http_status(:not_found)

      # The apps get a clean flag, so nothing shows a dead Time off link or Leave requests tab.
      get "/api/v1/employee/context", headers: worker_headers(real_worker, real_link)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["features"]).not_to include("leave_requests")
      get "/api/v1/employee/context", headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["features"]).to include("phone_clock" => true, "leave_requests" => true)

      # A 1099 contractor keeps the time clock but has no leave to request (Dec 23 walkthrough).
      TenantScope.with_company(company.id) { employee_a.update_columns(employment_type: "contractor") }
      get "/api/v1/employee/context", headers: worker_headers(worker_a, link_a)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("worker_type" => "1099")
      expect(response.parsed_body["features"]).to include("phone_clock" => true)
      expect(response.parsed_body["features"]).not_to include("leave_requests")
      TenantScope.with_company(company.id) { employee_a.update_columns(employment_type: "hourly") }

      get "/api/v1/supervisor/context", headers: headers_for(real_sup, target_company: real_company)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["companies"]).to include(a_hash_including("id" => real_company.id, "leave_requests_available" => false))
      get "/api/v1/supervisor/context", headers: headers_for(supervisor)
      expect(response.parsed_body["companies"]).to include(a_hash_including("id" => company.id, "leave_requests_available" => true))

      # The Roles & access guide never describes leave for a real company.
      real_guide = Timekeeping::RolesAccessGuide.payload(company: real_company, viewer: org_admin).slice(:self_review, :roles).to_json
      expect(real_guide).not_to match(/leave|time off/i)
      expect(Timekeeping::RolesAccessGuide.payload(company: company, viewer: org_admin).slice(:self_review, :roles).to_json).to match(/leave requests/i)

      expect(TenantScope.as_system(reason: "spec") { TimekeepingLeaveRequest.count }).to eq(0)
    end

    it "never surfaces a leave row through the schedule board or My Schedule for a real company with the phone clock open" do
      open_phone_clock_for_real_company!
      real_employee = create(:employee, company: real_company, department: nil, first_name: "Ria", last_name: "Real", employment_type: "hourly")
      real_worker = create(:user, role: :portal_employee, organization: organization, company: real_company, clerk_id: "user_lv_real_row")
      real_link = EmployeeAccountLink.create!(user: real_worker, company: real_company, employee: real_employee, status: "active")
      enable_employee_app!(real_company)

      # A leave row that exists anyway (the write paths refuse, so it is built directly).
      subject_id = TenantScope.with_company(real_company.id) do
        subject = TimekeepingClockSubject.create!(company: real_company, employee: real_employee, subject_kind: "employee")
        request = TimekeepingLeaveRequest.create!(
          company: real_company, clock_subject: subject, employee: real_employee, requested_by_user: real_worker, leave_type: "vacation",
          start_date: Date.new(2026, 12, 9), end_date: Date.new(2026, 12, 9), starts_at: guam.local(2026, 12, 9), ends_at: guam.local(2026, 12, 10)
        )
        TimekeepingLeaveRequestEvent.create!(company: real_company, leave_request: request, version: 0, event_type: "submitted",
          to_status: "pending", actor_user: real_worker, actor_role: "worker", created_at: Time.current)
        request.update!(status: "approved", version: 1, decided_at: Time.current, decided_by_user: org_admin)
        TimekeepingLeaveRequestEvent.create!(company: real_company, leave_request: request, version: 1, event_type: "approved",
          from_status: "pending", to_status: "approved", actor_user: org_admin, actor_role: "reviewer", created_at: Time.current)
        expect(TimekeepingLeaveRequest.approved.where(company_id: real_company.id).count).to eq(1)
        subject.id
      end

      get "/api/v1/admin/timekeeping_schedule_board", params: { week_start: "2026-12-06" }, headers: headers_for(org_admin, target_company: real_company)
      expect(response).to have_http_status(:ok), response.body
      workers = response.parsed_body.fetch("workers")
      expect(workers.map { |worker| worker["employee_id"] }).to include(real_employee.id)
      expect(workers.flat_map { |worker| worker["leave"] || [] }).to be_empty

      get "/api/v1/employee/schedule", params: { week_start: "2026-12-06" }, headers: worker_headers(real_worker, real_link)
      expect(response).to have_http_status(:ok), response.body
      days = response.parsed_body.dig("my_schedule", "days")
      expect(days).not_to be_empty
      expect(days.flat_map { |day| day["approved_leave"] || [] }).to be_empty

      range = { from_date: Date.new(2026, 12, 6), to_date: Date.new(2026, 12, 12) }
      expect(Timekeeping::LeaveRequests.approved_leave_for(company: real_company, clock_subject_id: subject_id, **range)).to eq([])
      expect(Timekeeping::LeaveRequests.board_leave_by_employee(company: real_company, **range)).to eq({})
    end

    it "supervisor leave endpoints return 404 when timekeeping.phone_clock is off" do
      real_sup = create(:user, role: :time_supervisor, organization: organization, company: real_company,
        email: "real-sup-#{SecureRandom.hex(4)}@example.com", clerk_id: "user_lv_real_sup_#{SecureRandom.hex(4)}")
      # Simulate the state where a supervisor assignment exists but phone_clock is later turned off.
      CompanyAssignment.new(user: real_sup, company: real_company, granted_by: org_admin).save!(validate: false)

      get "/api/v1/supervisor/timekeeping_leave_requests",
        headers: headers_for(real_sup, target_company: real_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      post "/api/v1/supervisor/timekeeping_leave_requests/1/approve",
        params: { expected_version: 0 }.to_json,
        headers: headers_for(real_sup, target_company: real_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      expect(ModuleSwitch.on?(real_company, Timekeeping::PhoneClock::SWITCH_KEY)).to be(false)
    end

    it "is off for a company without the demo phone clock switch" do
      real_employee = create(:employee, company: real_company, department: nil, first_name: "Ria", last_name: "Real")
      real_worker = create(:user, role: :portal_employee, organization: organization, company: real_company, clerk_id: "user_lv_real")
      real_link = EmployeeAccountLink.create!(user: real_worker, company: real_company, employee: real_employee, status: "active")
      enable_employee_app!(real_company)

      get "/api/v1/employee/leave_requests", headers: worker_headers(real_worker, real_link)
      expect(response).to have_http_status(:not_found)
      post "/api/v1/employee/leave_requests", params: { leave_type: "sick", start_date: "2026-12-18" }.to_json, headers: worker_headers(real_worker, real_link)
      expect(response).to have_http_status(:not_found)
      get "/api/v1/admin/timekeeping_leave_requests", headers: headers_for(org_admin, target_company: real_company)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
      post "/api/v1/admin/timekeeping_schedule_board/copy_week", params: {}.to_json, headers: headers_for(org_admin, target_company: real_company)
      expect(response).to have_http_status(:not_found)
      expect(ModuleSwitch.on?(real_company, Timekeeping::PhoneClock::SWITCH_KEY)).to be(false)
      expect(TenantScope.as_system(reason: "spec") { TimekeepingLeaveRequest.count }).to eq(0)
    end
  end
end
