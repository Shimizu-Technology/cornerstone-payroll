# frozen_string_literal: true

require "rails_helper"

# p2.09 (Phase 2 J3, J5): stuck time closed into review by the system, the
# staff-assisted punch and corrected clock-out, queue filters and sorting,
# bulk review with reasons and per-shift outcomes, stale-edit refusal, shift
# history, and timekeeping period locks with the authorized correction route.
RSpec.describe "Timekeeping stuck time, bulk review and period locks", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }

  let!(:organization) { create(:organization) }
  let!(:demo_company) do
    create(:company,
      organization: organization,
      name: "Harbor Demo Kitchen",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-p209-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-p209" })
  end
  let!(:real_company) { create(:company, organization: organization, name: "Real Client Co", demo: false) }

  let!(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: demo_company, clerk_id: "user_p209_admin", email: "admin@p209-demo.example")
  end
  let!(:reviewer) do
    create(:user, role: :manager, organization: organization, company: demo_company, name: "Rita Reviewer", clerk_id: "user_p209_reviewer",
      email: "reviewer@p209-demo.example")
  end

  def make_employee(first, last)
    TenantScope.with_company(demo_company.id) do
      create(:employee, company: demo_company, department: nil, first_name: first, last_name: last, email: "#{first.downcase}@p209-demo.example")
    end
  end

  let!(:ana) { make_employee("Ana", "Cruz") }
  let!(:ben) { make_employee("Ben", "Santos") }
  let!(:rae) { make_employee("Rae", "Reviewer") }

  let(:demo_origin) { "https://#{demo_company.subdomain_slug}.#{TenantSubdomainRegistry::DEFAULT_ROOT_DOMAIN}" }

  def staff_headers(user, company = demo_company)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  def make_worker(employee, clerk_id)
    user = create(:user, role: :portal_employee, organization: organization, company: demo_company, clerk_id: clerk_id, email: employee.email)
    link = TenantScope.with_company(demo_company.id) do
      EmployeeAccountLink.create!(company: demo_company, employee: employee, user: user, status: "active", activated_at: 2.days.ago)
    end
    [ user, link ]
  end

  def worker_headers(user, link)
    bearer(user.clerk_id, azp: demo_origin, fva: [ 0, 0 ], two_factor_enabled: true).merge(
      "X-Employee-Link-Id" => link.id.to_s,
      "Origin" => demo_origin
    )
  end

  def json_post(path, body, headers)
    post path, params: body.to_json, headers: headers.merge("CONTENT_TYPE" => "application/json")
  end

  def iso(day, hour, minute = 0)
    guam.local(2026, 12, day, hour, minute, 0).iso8601
  end

  around do |example|
    env_keys = [ "AUTH_ENABLED", "REQUIRE_MFA", DemoOutbound::ENV_KEY ]
    saved = env_keys.index_with { |key| ENV[key] }
    ENV["AUTH_ENABLED"] = "true"
    ENV["REQUIRE_MFA"] = "false"
    ENV[DemoOutbound::ENV_KEY] = %w[ana ben rae].map { |name| "#{name}@p209-demo.example" }.join(",")
    travel_to(guam.local(2026, 12, 7, 8, 0, 0))
    example.run
  ensure
    travel_back
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(demo_company, subdomain: true)
    TenantScope.with_company(demo_company.id) do
      ModuleSwitch.turn_on_for_demo!(demo_company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: nil)
    end
    TenantSubdomainRegistry.invalidate!
    CompanyAssignment.create!(user: reviewer, company: demo_company)
  end

  # Front (Ana, Rae) is reviewed by `reviewer` and `org_admin`; Back (Ben) by
  # `org_admin` only. Rae is the reviewer's own employee record.
  def set_up_groups!
    TenantScope.with_company(demo_company.id) do
      front = TimekeepingReviewGroup.create!(company: demo_company, name: "Front", status: "active", created_by_user: org_admin)
      back = TimekeepingReviewGroup.create!(company: demo_company, name: "Back", status: "active", created_by_user: org_admin)
      [ [ front, reviewer ], [ front, org_admin ], [ back, org_admin ] ].each do |group, user|
        TimekeepingReviewGroupReviewer.create!(company: demo_company, review_group: group, user: user, status: "active",
          assigned_by_user: org_admin, assigned_at: 10.days.ago)
      end
      { ana => front, rae => front, ben => back }.each do |employee, group|
        subject = TimekeepingClockSubject.find_or_create_by!(company: demo_company, employee: employee, subject_kind: "employee")
        TimekeepingWorkerAssignment.create!(company: demo_company, clock_subject: subject, employee: employee, review_group: group, version: 1,
          status: "active", assigned_by_user: org_admin, assigned_at: 10.days.ago)
      end
      EmployeeAccountLink.create!(company: demo_company, employee: rae, user: reviewer, status: "active", activated_at: 5.days.ago)
    end
  end

  def staff_entry!(employee, day, from_hour, to_hour, user: reviewer)
    json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries",
      { employee_id: employee.id, action_key: "entry-#{SecureRandom.hex(6)}", clocked_in_at: iso(day, from_hour), clocked_out_at: iso(day, to_hour),
        reason: "Paper timesheet", recovery_source: "missed_punch" },
      staff_headers(user))
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("shift", "id")
  end

  def review_index(user: reviewer, **params)
    get "/api/v1/admin/timekeeping_reviews", params: params, headers: staff_headers(user)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def shift_detail(shift_id, user: reviewer)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers(user)
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def revision_of(shift_id, user: reviewer)
    rev = shift_detail(shift_id, user: user).dig("shift", "source_revision")
    { expected_correction_revision: rev["correction_revision"], expected_decision_number: rev["decision_number"],
      expected_revision_token: rev["revision_token"] }
  end

  def decide(shift_id, status, reason, revision, user: reviewer, **extra)
    json_post("/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions",
      { action_key: "dec-#{SecureRandom.hex(6)}", review_status: status, reason: reason }.merge(revision).merge(extra), staff_headers(user))
  end

  def correct(shift_id, from, to, reason, revision, user: reviewer, **extra)
    json_post("/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections",
      { action_key: "cor-#{SecureRandom.hex(6)}", corrected_clocked_in_at: from, corrected_clocked_out_at: to, reason: reason }
        .merge(revision).merge(extra), staff_headers(user))
  end

  def bulk(items, reason, key: "bulk-#{SecureRandom.hex(6)}", status: "approved", user: reviewer)
    json_post("/api/v1/admin/timekeeping_reviews/bulk_decisions", { action_key: key, review_status: status, reason: reason, items: items },
      staff_headers(user))
  end

  def bulk_item(shift_id, user: reviewer)
    { shift_id: shift_id }.merge(revision_of(shift_id, user: user))
  end

  def audit_actions
    TenantScope.with_company(demo_company.id) { AuditLog.where(company_id: demo_company.id).pluck(:action) }
  end

  describe "staff-assisted punch and corrected clock-out" do
    it "clocks a worker in and out at a corrected time with reviewer, reason and audit evidence, inside the reviewer's scope only" do
      set_up_groups!
      clock_in_body = { employee_id: ana.id, action_key: "staff-in-1", clocked_in_at: iso(7, 7), reason: "Phone died at the gate" }
      json_post("/api/v1/admin/timekeeping_team/staff_assisted_clock_ins", clock_in_body, staff_headers(reviewer))
      expect(response).to have_http_status(:created), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      shift_id = response.parsed_body.dig("shift", "id")
      expect(response.parsed_body).to include("action" => "staff_assisted_clock_in", "reason" => "Phone died at the gate", "actor_name" => "Rita Reviewer")
      expect(response.parsed_body["shift"]).to include("status" => "working", "entry_source" => "manual_recovery")

      json_post("/api/v1/admin/timekeeping_team/staff_assisted_clock_ins", clock_in_body, staff_headers(reviewer))
      expect(response).to have_http_status(:created)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")

      json_post("/api/v1/admin/timekeeping_team/staff_assisted_clock_ins", clock_in_body.merge(action_key: "staff-in-2"), staff_headers(reviewer))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("already_clocked_in")

      json_post("/api/v1/admin/timekeeping_team/staff_assisted_clock_ins", clock_in_body.merge(action_key: "staff-in-3", employee_id: ben.id),
        staff_headers(reviewer))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("review_group_unauthorized")

      json_post("/api/v1/admin/timekeeping_team/staff_assisted_clock_ins", clock_in_body.merge(action_key: "staff-in-4", employee_id: rae.id),
        staff_headers(reviewer))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("self_review_forbidden")

      json_post("/api/v1/admin/timekeeping_team/staff_assisted_clock_ins", clock_in_body.merge(action_key: "staff-in-5", employee_id: ben.id, reason: " "),
        staff_headers(org_admin))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_reason")

      json_post("/api/v1/admin/timekeeping_team/staff_assisted_clock_ins",
        clock_in_body.merge(action_key: "staff-in-6", employee_id: ben.id, clocked_in_at: iso(7, 9)), staff_headers(org_admin))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("future_clock_time")

      travel_to(guam.local(2026, 12, 7, 13, 0, 0))
      clock_out_body = { employee_id: ana.id, shift_id: shift_id, action_key: "staff-out-1", clocked_out_at: iso(7, 12),
                         reason: "Left at noon; supervisor confirmed" }
      json_post("/api/v1/admin/timekeeping_team/staff_assisted_clock_outs", clock_out_body.merge(clocked_out_at: iso(7, 6)), staff_headers(reviewer))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_clock_out_time")

      json_post("/api/v1/admin/timekeeping_team/staff_assisted_clock_outs", clock_out_body, staff_headers(reviewer))
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("action" => "staff_assisted_clock_out", "corrected" => true)
      expect(response.parsed_body["shift"]).to include("status" => "completed", "worked_seconds" => 5 * 3600)

      json_post("/api/v1/admin/timekeeping_team/staff_assisted_clock_outs", clock_out_body.merge(action_key: "staff-out-2"), staff_headers(reviewer))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "shift_not_active", "auto_closed" => false)

      TenantScope.with_company(demo_company.id) do
        recovery = TimekeepingRecoveryEvent.where(company_id: demo_company.id, shift_id: shift_id).sole
        expect(recovery).to have_attributes(recovery_kind: "missed_clock_out", actor_user_id: reviewer.id, reason: "Left at noon; supervisor confirmed")
        expect(TimekeepingPunch.where(company_id: demo_company.id, shift_id: shift_id).pluck(:punch_type, :actor_user_id, :capture_channel))
          .to contain_exactly([ "clock_in", reviewer.id, "manual_recovery" ], [ "clock_out", reviewer.id, "manual_recovery" ])
        logs = AuditLog.where(company_id: demo_company.id, action: %w[timekeeping_shift#staff_assisted_clock_in timekeeping_shift#staff_assisted_clock_out])
        expect(logs.pluck(:user_id).uniq).to eq([ reviewer.id ])
        expect(logs.map { |log| log.metadata["reason"] }).to contain_exactly("Phone died at the gate", "Left at noon; supervisor confirmed")
      end

      history = shift_detail(shift_id).dig("shift", "history")
      expect(history.map { |event| [ event["kind"], event["actor"], event["channel"] ] }).to include(
        [ "clock_in", "Rita Reviewer", "staff_assisted" ], [ "clock_out", "Rita Reviewer", "staff_assisted" ], [ "recovery", "Rita Reviewer", "staff_assisted" ]
      )
      expect(review_index(flag: "staff_assisted")["shifts"].map { |row| row["id"] }).to eq([ shift_id ])
    end
  end

  describe "who entered a typed-in shift" do
    def provenance(shift)
      [ shift["entry_source"], shift["punches"].map { |punch| [ punch["punch_type"], punch["capture_channel"], punch["entered_by"] ] } ]
    end

    def log_work!(user, link, body)
      json_post("/api/v1/employee/clock/recoveries", { action_key: "log-#{SecureRandom.hex(6)}" }.merge(body), worker_headers(user, link))
      expect(response.status).to be_in([ 200, 201 ]), response.body
      response.parsed_body.dig("shift", "id")
    end

    it "tells a worker's own entry from a manager's by the entry channel, even when the same person makes both" do
      set_up_groups!
      ana_user, ana_link = make_worker(ana, "user_p209_ana")
      rae_link = TenantScope.with_company(demo_company.id) { EmployeeAccountLink.find_by!(company_id: demo_company.id, employee_id: rae.id) }
      travel_to(guam.local(2026, 12, 7, 18, 0, 0))

      logged = log_work!(ana_user, ana_link, recovery_kind: "completed_work", reason: "", clocked_in_at: iso(7, 8), clocked_out_at: iso(7, 11))
      recovered = log_work!(ana_user, ana_link, recovery_kind: "outage_shift", recovery_source: "outage", reason: "Phone had no signal",
        clocked_in_at: iso(7, 12), clocked_out_at: iso(7, 14))
      # Rita is a manager and an employee (Rae): her own logged work is a worker entry,
      # and the shift she records for Ana is a manager entry.
      own = log_work!(reviewer, rae_link, recovery_kind: "completed_work", reason: "", clocked_in_at: iso(7, 8), clocked_out_at: iso(7, 11))
      staff = staff_entry!(ana, 7, 15, 17)

      rows = review_index(user: org_admin)["shifts"].index_by { |row| row["id"] }
      worker_entry = [ "manual_recovery", [ [ "clock_in", "manual_recovery", "worker" ], [ "clock_out", "manual_recovery", "worker" ] ] ]
      [ logged, recovered, own ].each { |id| expect(provenance(rows.fetch(id))).to eq(worker_entry) }
      expect(provenance(rows.fetch(staff))).to eq(
        [ "manual_recovery", [ [ "clock_in", "manual_recovery", "staff" ], [ "clock_out", "manual_recovery", "staff" ] ] ]
      )

      history = shift_detail(logged)["shift"]["history"].map { |event| [ event["kind"], event["channel"], event["summary"] ] }
      expect(history).to contain_exactly(
        [ "clock_in", "worker", "Worker-entered clock-in" ], [ "clock_out", "worker", "Worker-entered clock-out" ],
        [ "recovery", "worker", "Logged completed work" ]
      )
      staff_history = shift_detail(staff)["shift"]["history"]
      expect(staff_history.map { |event| event["channel"] }.uniq).to eq([ "staff_assisted" ])
    end

    it "keeps a live phone clock-in as a phone shift when the worker enters the missed clock-out later" do
      set_up_groups!
      ana_user, ana_link = make_worker(ana, "user_p209_ana")
      json_post("/api/v1/employee/clock/in", { action_key: "ana-live-in" }, worker_headers(ana_user, ana_link))
      expect(response).to have_http_status(:created), response.body
      shift_id = response.parsed_body.dig("shift", "id")
      travel_to(guam.local(2026, 12, 7, 18, 0, 0))
      log_work!(ana_user, ana_link, recovery_kind: "missed_clock_out", recovery_source: "missed_punch", reason: "Forgot to clock out",
        shift_id: shift_id, clocked_out_at: iso(7, 16))

      shift = shift_detail(shift_id)["shift"]
      expect(provenance(shift)).to eq(
        [ "phone", [ [ "clock_in", "phone", nil ], [ "clock_out", "manual_recovery", "worker" ] ] ]
      )
      expect(shift["punches"].last["worker_entered_at"]).to eq(iso(7, 18))
      expect(shift["history"].map { |event| [ event["kind"], event["channel"], event["summary"] ] }).to include(
        [ "clock_in", "phone", "Clock-in" ], [ "clock_out", "worker", "Worker-entered clock-out (recorded at 6:00 PM)" ]
      )
    end
  end

  describe "stuck time" do
    it "shows a stuck shift, closes it after 12 hours into pending review as the system, and refuses the late clock-out" do
      set_up_groups!
      ana_user, ana_link = make_worker(ana, "user_p209_ana")
      travel_to(guam.local(2026, 12, 7, 6, 0, 0))
      json_post("/api/v1/employee/clock/in", { action_key: "ana-in" }, worker_headers(ana_user, ana_link))
      expect(response).to have_http_status(:created), response.body
      shift_id = response.parsed_body.dig("shift", "id")

      travel_to(guam.local(2026, 12, 7, 18, 30, 0))
      stuck = review_index(flag: "stuck")
      expect(stuck["shifts"].map { |row| [ row["id"], row["stuck"] ] }).to eq([ [ shift_id, true ] ])
      expect(stuck["stuck_after_hours"]).to eq(12)

      expect(Timekeeping::StuckShifts.new.sweep!).to eq(1)

      json_post("/api/v1/employee/clock/out", { action_key: "ana-out" }, worker_headers(ana_user, ana_link))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("not_clocked_in")

      expect(review_index(flag: "stuck")["shifts"]).to be_empty
      closed = review_index(flag: "auto_closed")
      row = closed["shifts"].sole
      expect(row).to include("id" => shift_id, "current_review_status" => "pending", "status" => "completed", "stuck" => false)
      expect(row["auto_closure"]).to include("author" => "system", "closed_at" => "2026-12-07T18:00:00+10:00",
        "original_clocked_in_at" => "2026-12-07T06:00:00+10:00", "threshold_hours" => 12.0)
      expect(closed.dig("summary", "auto_closed_count")).to eq(1)
      expect(shift_detail(shift_id).dig("shift", "history").last).to include("kind" => "auto_close", "actor" => "System", "channel" => "system")

      json_post("/api/v1/admin/timekeeping_team/staff_assisted_clock_outs",
        { employee_id: ana.id, shift_id: shift_id, action_key: "late-staff-out", clocked_out_at: iso(7, 14), reason: "Left at 2" },
        staff_headers(reviewer))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "shift_not_active", "auto_closed" => true)

      # The reviewer corrects it to the actual end, and the history keeps both.
      correct(shift_id, iso(7, 6), iso(7, 14), "Worker left at 2pm per supervisor", revision_of(shift_id))
      expect(response).to have_http_status(:created), response.body
      expect(shift_detail(shift_id).dig("shift", "history").map { |event| event["kind"] }).to eq(%w[clock_in auto_close correction])
    end
  end

  describe "queue filters, bulk review, stale edits and history" do
    it "filters and sorts, bulk approves eligible shifts with one reason, reports each refusal, refuses stale edits and reverses in bulk" do
      set_up_groups!
      first = staff_entry!(ana, 3, 9, 17)
      second = staff_entry!(ana, 4, 9, 17)
      third = staff_entry!(ana, 5, 9, 17)
      bens = staff_entry!(ben, 5, 9, 17, user: org_admin)
      raes = staff_entry!(rae, 5, 9, 17, user: org_admin)

      expect(review_index(sort: "oldest")["shifts"].map { |row| row["id"] }).to eq([ first, second, third, raes ])
      expect(review_index(sort: "newest")["shifts"].map { |row| row["id"] }.first(1)).to eq([ raes ])
      get "/api/v1/admin/timekeeping_reviews", params: { flag: "everything" }, headers: staff_headers(reviewer)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_flag_filter")
      get "/api/v1/admin/timekeeping_reviews", params: { sort: "sideways" }, headers: staff_headers(reviewer)
      expect(response.parsed_body["code"]).to eq("invalid_sort")

      stale_second = bulk_item(second)
      # A newer correction lands on the second shift after the reviewer loaded it.
      # (It changes the week's totals, so the other rows are loaded after it.)
      correct(second, iso(4, 9), iso(4, 16), "Left an hour early", revision_of(second, user: org_admin), user: org_admin)
      expect(response).to have_http_status(:created), response.body
      items = [ bulk_item(first), stale_second, bulk_item(third), bulk_item(bens, user: org_admin), bulk_item(raes, user: org_admin) ]

      bulk(items, " ")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_reason")

      # All or nothing: one stale, one out-of-group and one self-review row save none of the five.
      bulk(items, "Matches the posted schedule", key: "bulk-week-49-all")
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "bulk_review_refused", "requested" => 5, "saved" => 0)
      refused = response.parsed_body["refused"].to_h { |row| [ row["shift_id"], row["code"] ] }
      expect(refused).to eq(second => "stale_review_revision", bens => "review_group_unauthorized", raes => "self_review_forbidden")
      # The refusal says, in plain words, what changed and who changed it (row 13).
      stale_message = response.parsed_body["refused"].find { |row| row["shift_id"] == second }["message"]
      expect(stale_message).to start_with("This shift changed after you opened it: #{org_admin.name} edited its times at ")
      expect(stale_message).to end_with("Refresh the list to see the latest before saving.")
      expect(stale_message).not_to include("evidence")
      TenantScope.with_company(demo_company.id) do
        expect(TimekeepingShiftReviewDecision.where(company_id: demo_company.id, shift_id: [ first, third ])).to be_empty
      end

      eligible = [ items[0], items[2] ]
      bulk(eligible, "Matches the posted schedule", key: "bulk-week-49")
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body["summary"]).to eq({ "requested" => 2, "saved" => 2, "replayed" => 0, "refused" => 0 }), body["results"].to_json
      outcomes = body["results"].to_h { |row| [ row["shift_id"], row ] }
      expect(outcomes[first]).to include("outcome" => "saved", "review_status" => "approved", "decision_number" => 1)
      expect(outcomes[third]).to include("outcome" => "saved")

      bulk(eligible, "Matches the posted schedule", key: "bulk-week-49")
      expect(response.parsed_body["summary"]).to include("saved" => 0, "replayed" => 2, "refused" => 0)

      # A single stale save is refused with what changed, never applied over the newer edit.
      decide(second, "approved", "Looks right", items[1].except(:shift_id))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "stale_review_revision", "current_correction_revision" => 1,
        "expected_revision_token" => items[1][:expected_revision_token], "change" => "times_edited",
        "changed_by" => org_admin.name)
      expect(Time.iso8601(response.parsed_body["changed_at"])).to be_within(5.minutes).of(Time.current)
      TenantScope.with_company(demo_company.id) do
        expect(TimekeepingShiftReviewDecision.where(company_id: demo_company.id, shift_id: second)).to be_empty
        decision = TimekeepingShiftReviewDecision.find_by!(company_id: demo_company.id, shift_id: first)
        expect(decision.metadata["bulk_action_key"]).to eq("bulk-week-49")
        expect(decision).to have_attributes(reason: "Matches the posted schedule", actor_user_id: reviewer.id)
      end

      expect(review_index(status: "approved")["shifts"].map { |row| row["id"] }).to contain_exactly(first, third)

      bulk([ bulk_item(first) ], "Wrong day, send back", status: "needs_correction")
      expect(response.parsed_body["results"].sole).to include("outcome" => "saved", "review_status" => "needs_correction", "decision_number" => 2)
      detail = shift_detail(first)["shift"]
      expect(detail["current_review_status"]).to eq("needs_correction")
      decisions = detail["history"].select { |event| event["kind"] == "decision" }
      expect(decisions.map { |event| [ event["summary"], event["reason"], event["actor"], event["channel"] ] }).to eq([
        [ "Decision 1: approved (bulk)", "Matches the posted schedule", "Rita Reviewer", "bulk_review" ],
        [ "Decision 2: needs correction (bulk)", "Wrong day, send back", "Rita Reviewer", "bulk_review" ]
      ])

      bulk(Array.new(101) { |index| { shift_id: index + 1 } }, "Too many")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_bulk_items")
    end
  end

  describe "period locks and the authorized correction route" do
    it "locks reviewed time against routine writes, lets an organization admin correct it with an acknowledged override, and audits the unlock" do
      set_up_groups!
      locked_shift = staff_entry!(ana, 3, 9, 17)
      ana_user, ana_link = make_worker(ana, "user_p209_ana_lock")

      lock_body = { action_key: "lock-dec-1", starts_on: "2026-12-01", ends_on: "2026-12-05", reason: "Pay period reviewed" }
      # A reviewer without a time-lock grant can't lock (W-D).
      json_post("/api/v1/admin/timekeeping_period_locks", lock_body, staff_headers(reviewer))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("period_lock_unauthorized")

      json_post("/api/v1/admin/timekeeping_period_locks", lock_body, staff_headers(org_admin))
      expect(response).to have_http_status(:created), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      lock_id = response.parsed_body.dig("lock", "id")
      expect(response.parsed_body["lock"]).to include("status" => "locked", "locked_by" => org_admin.name, "lock_reason" => "Pay period reviewed")

      json_post("/api/v1/admin/timekeeping_period_locks", lock_body, staff_headers(org_admin))
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      json_post("/api/v1/admin/timekeeping_period_locks", lock_body.merge(action_key: "lock-dec-2", starts_on: "2026-12-05", ends_on: "2026-12-06"), staff_headers(org_admin))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("period_lock_overlap")
      json_post("/api/v1/admin/timekeeping_period_locks", lock_body.merge(action_key: "lock-dec-3", starts_on: "2026-12-06", ends_on: "2026-12-05"), staff_headers(org_admin))
      expect(response.parsed_body["code"]).to eq("invalid_period")

      get "/api/v1/admin/timekeeping_period_locks", headers: staff_headers(reviewer)
      expect(response.parsed_body).to include("can_lock" => false, "can_unlock" => false, "can_correct_locked_time" => false)
      get "/api/v1/admin/timekeeping_period_locks", headers: staff_headers(org_admin)
      expect(response.parsed_body).to include("can_unlock" => true, "can_correct_locked_time" => true)

      # Routine writes dated in the locked period are refused.
      json_post("/api/v1/admin/timekeeping_team/staff_assisted_entries",
        { employee_id: ana.id, action_key: "entry-locked", clocked_in_at: iso(4, 9), clocked_out_at: iso(4, 17), reason: "Paper",
          recovery_source: "missed_punch" }, staff_headers(reviewer))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "period_locked", "locked_period" => include("id" => lock_id))

      json_post("/api/v1/employee/clock/recoveries",
        { action_key: "ana-outage", recovery_kind: "outage_shift", recovery_source: "outage", reason: "Network down",
          clocked_in_at: iso(4, 9), clocked_out_at: iso(4, 12) }, worker_headers(ana_user, ana_link))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("period_locked")

      revision = revision_of(locked_shift)
      expect(shift_detail(locked_shift).dig("shift", "period_lock")).to include("id" => lock_id)
      decide(locked_shift, "approved", "Fine", revision)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "period_locked", "authorized_correction_available" => false)

      decide(locked_shift, "approved", "Fine", revision, locked_period_override: true)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("period_lock_override_unauthorized")

      bulk([ bulk_item(locked_shift) ], "Bulk in a locked week")
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["refused"].sole).to include("shift_id" => locked_shift.to_s, "code" => "period_locked")

      correct(locked_shift, iso(3, 9), iso(3, 15), "Timesheet showed 3pm", revision, user: org_admin)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "period_locked", "authorized_correction_available" => true)

      # The authorized correction route: same request, lock acknowledged.
      correct(locked_shift, iso(3, 9), iso(3, 15), "Timesheet showed 3pm", revision, user: org_admin, locked_period_override: true)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("correction", "metadata", "locked_period_override")).to include("id" => lock_id, "acknowledged" => true)
      decide(locked_shift, "approved", "Approved after the timesheet fix", revision_of(locked_shift, user: org_admin), user: org_admin,
        locked_period_override: true)
      expect(response).to have_http_status(:created), response.body
      expect(audit_actions.count("timekeeping_period_lock#authorized_override")).to eq(2)
      overrides = shift_detail(locked_shift, user: org_admin).dig("shift", "history").select { |event| event["locked_period_override"] }
      expect(overrides.map { |event| event["kind"] }).to eq(%w[correction decision])

      json_post("/api/v1/admin/timekeeping_period_locks/#{lock_id}/unlock", { action_key: "unlock-1", reason: "Late timesheet" }, staff_headers(reviewer))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("period_unlock_unauthorized")

      json_post("/api/v1/admin/timekeeping_period_locks/#{lock_id}/unlock", { action_key: "unlock-1", reason: " " }, staff_headers(org_admin))
      expect(response.parsed_body["code"]).to eq("invalid_reason")
      json_post("/api/v1/admin/timekeeping_period_locks/#{lock_id}/unlock", { action_key: "unlock-1", reason: "Late timesheet" }, staff_headers(org_admin))
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["lock"]).to include("status" => "unlocked", "unlock_reason" => "Late timesheet")
      json_post("/api/v1/admin/timekeeping_period_locks/#{lock_id}/unlock", { action_key: "unlock-1", reason: "Late timesheet" }, staff_headers(org_admin))
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      json_post("/api/v1/admin/timekeeping_period_locks/#{lock_id}/unlock", { action_key: "unlock-2", reason: "Again" }, staff_headers(org_admin))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("period_already_unlocked")
      expect(audit_actions).to include("timekeeping_period_lock#lock", "timekeeping_period_lock#unlock")

      # Unlocked, routine review works again.
      decide(locked_shift, "needs_correction", "Recheck the break", revision_of(locked_shift))
      expect(response).to have_http_status(:created), response.body

      # Today and later days can't be locked from the app, so nobody strands a live shift.
      json_post("/api/v1/admin/timekeeping_period_locks", lock_body.merge(action_key: "lock-today", starts_on: "2026-12-06", ends_on: "2026-12-07"), staff_headers(org_admin))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("period_not_ended")

      # A lock that covers today (made directly) refuses the worker's clock-in.
      TenantScope.with_company(demo_company.id) do
        TimekeepingPeriodLock.create!(company: demo_company, starts_on: Date.new(2026, 12, 6), ends_on: Date.new(2026, 12, 8), status: "locked",
          lock_reason: "Seeded", locked_by_user: org_admin, locked_at: Time.current, action_key: "lock-today-direct", request_fingerprint: "c" * 64)
      end
      json_post("/api/v1/employee/clock/in", { action_key: "ana-in-locked" }, worker_headers(ana_user, ana_link))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("period_locked")
    end
  end

  describe "locking with live shifts and Sign in as" do
    it "refuses a lock that covers a worker still clocked in, and locks once the shift is closed" do
      set_up_groups!
      shift = TenantScope.with_company(demo_company.id) do
        subject = TimekeepingClockSubject.find_or_create_by!(company: demo_company, employee: ana, subject_kind: "employee")
        TimekeepingShift.create!(
          company: demo_company, clock_subject: subject,
          module_switch: CompanyModuleSwitch.open.find_by!(company_id: demo_company.id, key: Timekeeping::PhoneClock::SWITCH_KEY),
          status: "working", timezone: "Pacific/Guam", clocked_in_at: guam.local(2026, 12, 4, 9, 0, 0), clock_in_work_date: Date.new(2026, 12, 4),
          workweek_started_on: Date.new(2026, 12, 3)
        )
      end
      body = { action_key: "lock-open", starts_on: "2026-12-01", ends_on: "2026-12-05", reason: "Pay period reviewed" }

      json_post("/api/v1/admin/timekeeping_period_locks", body, staff_headers(org_admin))
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "period_has_open_shifts", "open_shift_count" => 1)
      expect(TenantScope.with_company(demo_company.id) { TimekeepingPeriodLock.count }).to eq(0)

      TenantScope.with_company(demo_company.id) do
        shift.update!(status: "completed", clocked_out_at: guam.local(2026, 12, 4, 17, 0, 0), clock_out_work_date: Date.new(2026, 12, 4),
          worked_seconds: 8 * 3600)
      end
      json_post("/api/v1/admin/timekeeping_period_locks", body, staff_headers(org_admin))
      expect(response).to have_http_status(:created), response.body
    end

    it "refuses review writes and locked-period overrides from a Sign in as session" do
      set_up_groups!
      shift_id = staff_entry!(ana, 3, 9, 17)
      impersonated = ->(user) { staff_headers(user).merge(bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, act: { "sub" => "user_support" })) }

      json_post("/api/v1/admin/timekeeping_reviews/bulk_decisions",
        { action_key: "imp-bulk", review_status: "approved", reason: "Fine", items: [ bulk_item(shift_id) ] }, impersonated.call(reviewer))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("impersonation_forbidden")

      json_post("/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections",
        { action_key: "imp-cor", corrected_clocked_in_at: iso(3, 9), corrected_clocked_out_at: iso(3, 15), reason: "Timesheet",
          locked_period_override: true }.merge(revision_of(shift_id, user: org_admin)), impersonated.call(org_admin))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("impersonation_forbidden")

      json_post("/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions",
        { action_key: "imp-dec", review_status: "approved", reason: "Fine", locked_period_override: true }.merge(revision_of(shift_id, user: org_admin)),
        impersonated.call(org_admin))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("impersonation_forbidden")

      # Reads stay open to the same session, and carry the override flag the screen needs on first load.
      get "/api/v1/admin/timekeeping_reviews", headers: impersonated.call(org_admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["can_correct_locked_time"]).to be(true)
      get "/api/v1/admin/timekeeping_reviews", headers: staff_headers(reviewer)
      expect(response.parsed_body["can_correct_locked_time"]).to be(false)
    end
  end

  describe "dark launch" do
    it "answers 404 on every new endpoint while Phone clock is off for the company" do
      CompanyAssignment.create!(user: reviewer, company: real_company)
      [
        [ :get, "/api/v1/admin/timekeeping_period_locks", nil ],
        [ :post, "/api/v1/admin/timekeeping_period_locks", { action_key: "x", starts_on: "2026-12-01", ends_on: "2026-12-02", reason: "x" } ],
        [ :post, "/api/v1/admin/timekeeping_period_locks/1/unlock", { action_key: "x", reason: "x" } ],
        [ :post, "/api/v1/admin/timekeeping_reviews/bulk_decisions", { action_key: "x", review_status: "approved", reason: "x", items: [] } ],
        [ :post, "/api/v1/admin/timekeeping_team/staff_assisted_clock_ins", { employee_id: 1, action_key: "x", clocked_in_at: iso(7, 7), reason: "x" } ],
        [ :post, "/api/v1/admin/timekeeping_team/staff_assisted_clock_outs", { employee_id: 1, shift_id: 1, action_key: "x", clocked_out_at: iso(7, 7),
                                                                              reason: "x" } ]
      ].each do |verb, path, body|
        if verb == :get
          get path, headers: staff_headers(org_admin, real_company)
        else
          json_post(path, body, staff_headers(org_admin, real_company))
        end
        expect(response).to have_http_status(:not_found), "#{path}: #{response.status} #{response.body}"
        expect(response.parsed_body["code"]).to eq("module_switched_off")
      end
      expect(Timekeeping::StuckShifts.new.sweep!).to eq(0)
    end
  end
end
