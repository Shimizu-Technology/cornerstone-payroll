# frozen_string_literal: true

require "rails_helper"

# p1.08 B4a stale shifts (spec 4.20, 8.4, 8.6, 8.12, 11.3 B4a, 12 #18): the
# shift's own schedule matched to its clock-in, or 14 hours; every automatic
# stale_shift_review write; the 12-hour unscheduled review; fresh worker
# choices on stale-category errors; worker_status on stored rejections.
# Dec 7, 2026 is a Monday.
RSpec.describe "Kiosk stale shifts", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Kiosk Stale Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-stale-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-stale-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_kiosk_stale_admin") }
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Luis", last_name: "Reyes") }
  let(:auth) { ->(_locked) { admin } }
  let(:assignments) { Timekeeping::Assignments.new }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "luis.stale@demo-clock.example"
    travel_to(guam.local(2026, 12, 4, 9))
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

    in_company do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      @site = assignments.create_site!(company: company, params: { name: "Tamuning Clinic", code: "TAM" }, authorize: auth)[:id]
      @category = assignments.create_work_category!(company: company, params: { name: "Line cook", code: "LC" }, authorize: auth)[:id]
      @other_category = assignments.create_work_category!(company: company, params: { name: "Prep", code: "PR" }, authorize: auth)[:id]
    end
    assign!(schedule: nil)
    @device = pair_kiosk!("Counter Tablet")
    @pin = assign_pin!(employee)
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(company)
  end

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def admin_headers
    bearer(admin.clerk_id).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def pair_kiosk!(name)
    post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site, name: name }.to_json, headers: admin_headers
    expect(response).to have_http_status(:created), response.body
    device_id = response.parsed_body.dig("device", "id")
    post "/api/v1/kiosk/pair", params: { pairing_code: response.parsed_body.fetch("pairing_code") }.to_json,
      headers: { "CONTENT_TYPE" => "application/json" }
    expect(response).to have_http_status(:created)
    { id: device_id, token: response.parsed_body.fetch("device_token") }
  end

  def assign_pin!(target)
    post "/api/v1/admin/timekeeping_kiosks/workers/#{target.id}/pin", params: {}.to_json, headers: admin_headers
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("pin")
  end

  # Minutes from midnight; workdays are 0 (Sunday) to 6.
  def schedule!(name, start_minutes, end_minutes, workdays:, crosses_midnight: false)
    in_company do
      assignments.create_schedule!(company: company, authorize: auth, params: {
        name: name, timezone: "Pacific/Guam", workdays: workdays, start_time_minutes: start_minutes,
        end_time_minutes: end_minutes, crosses_midnight: crosses_midnight, early_clock_in_minutes: 5
      })[:id]
    end
  end

  def assign!(schedule:, categories: [ @category, @other_category ])
    in_company do
      assignments.assign_worker!(company: company, employee_id: employee.id, authorize: auth, params: {
        site_ids: [ @site ], primary_site_id: @site, schedule_id: schedule, work_category_ids: categories
      })
    end
  end

  def at(local, &block)
    travel_to(guam.parse(local), with_usec: true, &block)
  end

  def sign_in!
    post "/api/v1/kiosk/sessions", params: { pin: @pin }.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => @device[:token] }
    expect(response).to have_http_status(:created), response.body
    @session = response.parsed_body
    @session.fetch("session_token")
  end

  def kiosk_post(path, body, token: sign_in!)
    post "/api/v1/kiosk/#{path}", params: body.to_json, headers: {
      "CONTENT_TYPE" => "application/json",
      "X-Kiosk-Device-Token" => @device[:token],
      "X-Kiosk-Session-Token" => token
    }
    response
  end

  # Clocks in with a work category, so the clock-in captures the schedule.
  def clock_in_at(local)
    at(local) do
      token = sign_in!
      kiosk_post("clock/in", { action_key: "in-#{SecureRandom.hex(4)}", work_category_id: @category,
                               assignment_version: @session.dig("worker", "assignment_version") }, token: token)
      expect(response).to have_http_status(:created), response.body
    end
    response.parsed_body.dig("shift", "id")
  end

  def open_check_at(local)
    at(local) { sign_in! }
    @session.dig("worker", "active_shift", "open_check")
  end

  def clock_out_at(local, **body)
    at(local) { kiosk_post("clock/out", { action_key: "out-#{SecureRandom.hex(4)}" }.merge(body)) }
  end

  def start_break_at(local, type = "paid_rest", **body)
    at(local) { kiosk_post("breaks/start", { action_key: "bs-#{SecureRandom.hex(4)}", break_type: type }.merge(body)) }
  end

  def end_break_at(local, **body)
    at(local) { kiosk_post("breaks/end", { action_key: "be-#{SecureRandom.hex(4)}" }.merge(body)) }
  end

  def stale_reviews
    in_company { TimekeepingShiftException.where(company_id: company.id, exception_type: "stale_shift_review").order(:id).to_a }
  end

  def iso(local)
    guam.parse(local).iso8601
  end

  describe "the stale check (every row of spec 4.20's table)" do
    it "ignores a 6–2 schedule for a 5:01 PM cover clock-in and waits for 14 hours" do
      assign!(schedule: schedule!("Days", 6 * 60, 14 * 60, workdays: [ 1, 2, 3, 4, 5 ]))
      clock_in_at("2026-12-07 17:01")
      expect(open_check_at("2026-12-07 17:02")).to eq("state" => "ok")
      expect(open_check_at("2026-12-08 07:00")).to eq("state" => "ok")
      expect(open_check_at("2026-12-08 07:01")).to eq("state" => "stale", "reason" => "elapsed", "open_seconds" => 14 * 3600,
        "occurrence" => nil)
    end

    it "matches an 11:45 PM clock-in to the next day's 12:30 AM occurrence" do
      assign!(schedule: schedule!("Night", 30, 8 * 60 + 30, workdays: (0..6).to_a))
      clock_in_at("2026-12-06 23:45")
      expect(open_check_at("2026-12-07 00:46")).to eq("state" => "ok")
      expect(open_check_at("2026-12-07 11:29")).to eq("state" => "ok")
      expect(open_check_at("2026-12-07 11:30")).to eq(
        "state" => "stale", "reason" => "schedule", "open_seconds" => 11 * 3600 + 45 * 60,
        "occurrence" => { "start_at" => iso("2026-12-07 00:30"), "end_at" => iso("2026-12-07 08:30") }
      )
    end

    it "keeps a 10 PM–6 AM shift normal overnight and stale at 9:00 AM" do
      assign!(schedule: schedule!("Overnight", 22 * 60, 6 * 60, workdays: [ 1, 2, 3, 4, 5 ], crosses_midnight: true))
      clock_in_at("2026-12-07 21:55")
      expect(open_check_at("2026-12-08 02:00")).to eq("state" => "ok")
      expect(open_check_at("2026-12-08 08:59")).to eq("state" => "ok")
      expect(open_check_at("2026-12-08 09:00")).to include("state" => "stale", "reason" => "schedule",
        "occurrence" => { "start_at" => iso("2026-12-07 22:00"), "end_at" => iso("2026-12-08 06:00") })
    end

    it "uses 14 hours for a Saturday clock-in on a Monday-to-Friday schedule" do
      assign!(schedule: schedule!("Days", 6 * 60, 14 * 60, workdays: [ 1, 2, 3, 4, 5 ]))
      clock_in_at("2026-12-05 09:00")
      expect(open_check_at("2026-12-05 17:00")).to eq("state" => "ok")
      expect(open_check_at("2026-12-05 22:59")).to eq("state" => "ok")
      expect(open_check_at("2026-12-05 23:00")).to include("state" => "stale", "reason" => "elapsed", "occurrence" => nil)
    end

    it "changes nothing when the worker is reassigned to another schedule mid-shift" do
      assign!(schedule: schedule!("Days", 6 * 60, 14 * 60, workdays: [ 1, 2, 3, 4, 5 ]))
      clock_in_at("2026-12-07 05:55")
      assign!(schedule: schedule!("Mornings", 6 * 60, 10 * 60, workdays: [ 1, 2, 3, 4, 5 ]))
      expect(open_check_at("2026-12-07 13:30")).to eq("state" => "ok")
      expect(open_check_at("2026-12-07 16:59")).to eq("state" => "ok")
      expect(open_check_at("2026-12-07 17:00")).to include("state" => "stale", "reason" => "schedule")
    end

    it "falls back to 14 hours when the captured schedule is edited mid-shift" do
      schedule_id = schedule!("Days", 6 * 60, 14 * 60, workdays: [ 1, 2, 3, 4, 5 ])
      assign!(schedule: schedule_id)
      clock_in_at("2026-12-07 05:55")
      at("2026-12-07 10:00") { in_company { TimekeepingSchedule.find(schedule_id).update!(end_time_minutes: 12 * 60) } }
      expect(open_check_at("2026-12-07 17:00")).to eq("state" => "ok")
      expect(open_check_at("2026-12-07 19:55")).to include("state" => "stale", "reason" => "elapsed", "occurrence" => nil)
    end

    it "uses 14 hours for a shift with no schedule, and a date change alone is not stale" do
      clock_in_at("2026-12-07 22:00")
      expect(open_check_at("2026-12-08 01:00")).to eq("state" => "ok")
      expect(open_check_at("2026-12-08 11:59")).to eq("state" => "ok")
      expect(open_check_at("2026-12-08 12:00")).to include("state" => "stale", "reason" => "elapsed")
    end

    it "checks a shift on a break too" do
      clock_in_at("2026-12-07 06:00")
      expect(start_break_at("2026-12-07 19:00", "unpaid_meal")).to have_http_status(:created)
      at("2026-12-07 20:00") { sign_in! }
      expect(@session.dig("worker", "status")).to eq("on_break")
      expect(@session.dig("worker", "active_shift", "open_check")).to include("state" => "stale", "reason" => "elapsed")
    end
  end

  describe "automatic stale_shift_review writes" do
    it "saves an unanswered clock-out of a stale shift with a review, worker_answer none" do
      shift_id = clock_in_at("2026-12-07 06:00")
      expect(clock_out_at("2026-12-07 21:00", action_key: "stale-out")).to have_http_status(:ok), response.body
      body = response.parsed_body
      review = stale_reviews.sole
      expect(body["review_exceptions"]).to eq([ { "id" => review.id.to_s, "exception_type" => "stale_shift_review" } ])
      expect(review).to have_attributes(shift_id: shift_id.to_i, capture_channel: "kiosk", actor_user_id: nil,
        kiosk_device_id: @device[:id].to_i, kiosk_session_id: be_present,
        client_action_key: "internal/kiosk/stale_shift_review/#{Digest::SHA256.hexdigest('stale-out/stale_shift_review')}")
      expect(review.metadata).to include("action_kind" => "clock_out", "worker_answer" => "none", "check_reason" => "elapsed",
        "open_seconds" => 15 * 3600, "occurrence" => nil)
      expect(review.metadata).not_to have_key("break_id")
      expect(review.evidence_summary).to eq("Clocked out 15 h 0 min after clock-in. Worker answer: none.")
      in_company { expect(TimekeepingShift.find(shift_id).status).to eq("completed") }

      # The replay returns the stored answer, review list included.
      at("2026-12-07 21:01") do
        kiosk_post("clock/out", { action_key: "stale-out" })
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(response.parsed_body).to eq(body)
        kiosk_post("clock/out", { action_key: "stale-out", shift_check: "still_working" })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("clock_action_key_reused")
      end
      expect(stale_reviews.size).to eq(1)
    end

    it "completes a forgotten clock-out with one review naming the schedule" do
      assign!(schedule: schedule!("Days", 6 * 60, 14 * 60, workdays: [ 1, 2, 3, 4, 5 ]))
      shift_id = clock_in_at("2026-12-07 05:58")
      expect(clock_out_at("2026-12-07 17:30", shift_check: "forgot_clock_out")).to have_http_status(:ok), response.body
      expect(response.parsed_body["status"]).to eq("completed")
      review = stale_reviews.sole
      expect(review.metadata).to include("action_kind" => "clock_out", "worker_answer" => "forgot_clock_out",
        "check_reason" => "schedule",
        "occurrence" => { "start_at" => iso("2026-12-07 06:00"), "end_at" => iso("2026-12-07 14:00") })
      expect(review.reason).to include("forgot to clock out")
      in_company { expect(TimekeepingShift.find(shift_id)).to have_attributes(status: "completed") }
    end

    it "writes nothing when the worker said they were still working on a scheduled shift" do
      assign!(schedule: schedule!("Days", 6 * 60, 14 * 60, workdays: [ 1, 2, 3, 4, 5 ]))
      clock_in_at("2026-12-07 05:58")
      expect(clock_out_at("2026-12-07 17:30", shift_check: "still_working")).to have_http_status(:ok)
      expect(response.parsed_body["review_exceptions"]).to eq([])
      expect(stale_reviews).to be_empty
    end

    it "starts breaks on an unanswered stale shift, each with a review naming its break" do
      clock_in_at("2026-12-07 06:00")
      expect(start_break_at("2026-12-07 20:00")).to have_http_status(:created), response.body
      first_break = response.parsed_body.dig("break", "id")
      expect(response.parsed_body["review_exceptions"].map { |row| row["exception_type"] }).to eq([ "stale_shift_review" ])
      expect(end_break_at("2026-12-07 20:05", shift_check: "still_working")).to have_http_status(:ok)
      expect(response.parsed_body["review_exceptions"]).to eq([])
      expect(start_break_at("2026-12-07 20:30")).to have_http_status(:created)
      second_break = response.parsed_body.dig("break", "id")

      expect(stale_reviews.map { |row| row.metadata.values_at("action_kind", "break_id", "worker_answer") }).to eq([
        [ "break_start", first_break, "none" ], [ "break_start", second_break, "none" ]
      ])
      expect(stale_reviews.first.evidence_summary).to eq("Started a break 14 h 0 min after clock-in. Worker answer: none.")
    end

    it "starts a break on a stale shift answered still working with no review, and never as a forgotten clock-out" do
      clock_in_at("2026-12-07 06:00")
      expect(start_break_at("2026-12-07 20:00", shift_check: "still_working")).to have_http_status(:created)
      expect(response.parsed_body["review_exceptions"]).to eq([])
      expect(start_break_at("2026-12-07 20:01", shift_check: "forgot_clock_out")).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_shift_check")
      expect(stale_reviews).to be_empty
    end

    it "ends a break on an unanswered stale shift with a review, and with clock_out another for the clock-out" do
      clock_in_at("2026-12-07 06:00")
      expect(start_break_at("2026-12-07 13:00")).to have_http_status(:created)
      brk = response.parsed_body.dig("break", "id")
      expect(end_break_at("2026-12-07 20:10")).to have_http_status(:ok), response.body
      expect(start_break_at("2026-12-07 20:30", shift_check: "still_working")).to have_http_status(:created)
      second = response.parsed_body.dig("break", "id")
      expect(end_break_at("2026-12-07 20:40", clock_out: true)).to have_http_status(:ok), response.body
      expect(response.parsed_body["action"]).to eq("break_end_clock_out")

      expect(stale_reviews.map { |row| row.metadata.values_at("action_kind", "break_id", "worker_answer", "check_reason") }).to eq([
        [ "break_end", brk, "none", "elapsed" ], [ "break_end_clock_out", second, "none", "elapsed" ]
      ])
      expect(in_company { TimekeepingShiftException.where(exception_type: "long_break_review").count }).to eq(1)
    end

    it "refuses an unknown shift_check" do
      clock_in_at("2026-12-07 06:00")
      expect(clock_out_at("2026-12-07 21:00", shift_check: "maybe")).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_shift_check")
      in_company { expect(TimekeepingShift.active.count).to eq(1) }
    end
  end

  # p1.08 B5: the 14, 3 and 12 hours are the company's policy, and each
  # review keeps the threshold that fired plus the three settings.
  describe "the company's stale-shift thresholds" do
    def set_policy!(**attributes)
      BreakPolicyHelpers.policy_settings!(company, **attributes)
    end

    it "records the default thresholds on a review" do
      clock_in_at("2026-12-07 22:58")
      clock_out_at("2026-12-08 10:58")
      expect(stale_reviews.sole.metadata).to include("threshold_seconds" => 12 * 3600, "stale_shift_hours" => 14,
        "stale_shift_post_schedule_hours" => 3, "unscheduled_long_shift_hours" => 12)
    end

    it "asks after 13 hours open and records that threshold on an unanswered clock-out" do
      set_policy!(stale_shift_hours: 13)
      clock_in_at("2026-12-07 06:00")
      expect(open_check_at("2026-12-07 18:59")).to eq("state" => "ok")
      expect(open_check_at("2026-12-07 19:00")).to include("state" => "stale", "reason" => "elapsed")
      expect(clock_out_at("2026-12-07 19:00")).to have_http_status(:ok), response.body
      expect(stale_reviews.sole.metadata).to include("check_reason" => "elapsed", "worker_answer" => "none",
        "threshold_seconds" => 13 * 3600, "stale_shift_hours" => 13)
    end

    it "asks 1 hour past the scheduled end with a 1-hour grace" do
      set_policy!(stale_shift_post_schedule_hours: 1)
      assign!(schedule: schedule!("Days", 6 * 60, 14 * 60, workdays: [ 1, 2, 3, 4, 5 ]))
      clock_in_at("2026-12-07 06:00")
      expect(open_check_at("2026-12-07 14:59")).to eq("state" => "ok")
      expect(open_check_at("2026-12-07 15:00")).to include("state" => "stale", "reason" => "schedule")
      expect(clock_out_at("2026-12-07 15:00")).to have_http_status(:ok), response.body
      expect(stale_reviews.sole.metadata).to include("check_reason" => "schedule", "threshold_seconds" => 3600,
        "stale_shift_post_schedule_hours" => 1)
    end

    it "reviews an unscheduled 8-hour clock-out with the configured hours in the reason" do
      set_policy!(unscheduled_long_shift_hours: 8)
      clock_in_at("2026-12-07 06:00")
      expect(clock_out_at("2026-12-07 13:59")).to have_http_status(:ok)
      expect(stale_reviews).to be_empty
      clock_in_at("2026-12-07 14:30")
      expect(clock_out_at("2026-12-07 22:30")).to have_http_status(:ok), response.body
      review = stale_reviews.sole
      expect(review.metadata).to include("check_reason" => "long_unscheduled", "threshold_seconds" => 8 * 3600,
        "unscheduled_long_shift_hours" => 8)
      expect(review.reason).to include("open 8 hours or more with no matching schedule")
    end
  end

  describe "the 12-hour unscheduled review (spec 8.12)" do
    it "reviews a 12-hour clock-out with no schedule without asking" do
      clock_in_at("2026-12-07 22:58")
      expect(open_check_at("2026-12-08 10:58")).to eq("state" => "ok")
      expect(clock_out_at("2026-12-08 10:58")).to have_http_status(:ok), response.body
      review = stale_reviews.sole
      expect(review.metadata).to include("action_kind" => "clock_out", "check_reason" => "long_unscheduled",
        "worker_answer" => "none", "open_seconds" => 12 * 3600)
      expect(review.reason).to include("12 hours or more with no matching schedule")
    end

    it "writes nothing at 11 hours 59 minutes" do
      clock_in_at("2026-12-07 22:58")
      expect(clock_out_at("2026-12-08 10:57")).to have_http_status(:ok)
      expect(response.parsed_body["review_exceptions"]).to eq([])
      expect(stale_reviews).to be_empty
    end

    it "writes nothing for a shift that matched its schedule, clocked out at 12 hours before end + 3 hours" do
      assign!(schedule: schedule!("Long nights", 22 * 60, 10 * 60, workdays: [ 1, 2, 3, 4, 5 ], crosses_midnight: true))
      clock_in_at("2026-12-07 21:58")
      expect(clock_out_at("2026-12-08 09:58")).to have_http_status(:ok)
      expect(stale_reviews).to be_empty
    end

    it "writes one review, not two, for a 15-hour shift answered still working" do
      clock_in_at("2026-12-07 06:00")
      expect(open_check_at("2026-12-07 21:00")).to include("state" => "stale")
      expect(clock_out_at("2026-12-07 21:00", shift_check: "still_working")).to have_http_status(:ok)
      review = stale_reviews.sole
      expect(review.metadata).to include("check_reason" => "long_unscheduled", "worker_answer" => "still_working")
    end

    it "reviews a long unscheduled Go home (breaks/end with clock_out)" do
      clock_in_at("2026-12-07 06:00")
      expect(start_break_at("2026-12-07 17:50")).to have_http_status(:created)
      brk = response.parsed_body.dig("break", "id")
      expect(end_break_at("2026-12-07 18:00", clock_out: true)).to have_http_status(:ok), response.body
      expect(stale_reviews.sole.metadata).to include("action_kind" => "break_end_clock_out", "break_id" => brk,
        "check_reason" => "long_unscheduled", "worker_answer" => "none")
    end
  end

  describe "fresh worker choices on stale-category errors" do
    def clock_in_with(category:, version:)
      at("2026-12-07 08:00") do
        kiosk_post("clock/in", { action_key: "in-#{SecureRandom.hex(4)}", work_category_id: category, assignment_version: version })
      end
    end

    it "includes the current assignment version and categories, read under the same locks" do
      at("2026-12-07 07:59") { sign_in! }
      old_version = @session.dig("worker", "assignment_version")
      assign!(schedule: nil, categories: [ @category ])
      in_company { @new_version = TimekeepingWorkerAssignment.active.find_by!(employee_id: employee.id).version }
      fresh = { "assignment_version" => @new_version,
                "allowed_work_categories" => [ { "id" => @category.to_s, "name" => "Line cook", "code" => "LC" } ] }

      expect(clock_in_with(category: @category, version: old_version)).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "assignment_changed", "worker" => fresh)

      expect(clock_in_with(category: @other_category, version: @new_version)).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "work_category_not_assigned", "worker" => fresh)

      assign!(schedule: nil, categories: [ @category, @other_category ])
      in_company { assignments.archive_work_category!(company: company, id: @other_category, authorize: auth) }
      in_company { @latest = TimekeepingWorkerAssignment.active.find_by!(employee_id: employee.id).version }
      expect(clock_in_with(category: @other_category, version: @latest)).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "work_category_archived", "worker" => {
        "assignment_version" => @latest,
        "allowed_work_categories" => [ { "id" => @category.to_s, "name" => "Line cook", "code" => "LC" } ]
      })
      in_company { expect(TimekeepingShift.count).to eq(0) }
    end
  end

  describe "worker_status on stored rejections" do
    it "says where the worker stands, with the break when on one" do
      expect(clock_out_at("2026-12-07 07:00")).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "not_clocked_in", "worker_status" => "clocked_out", "active_shift" => nil)

      shift_id = clock_in_at("2026-12-07 08:00")
      at("2026-12-07 08:05") { kiosk_post("clock/in", { action_key: "again-1" }) }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "already_clocked_in", "worker_status" => "working")
      expect(response.parsed_body.dig("active_shift", "id")).to eq(shift_id)
      expect(response.parsed_body).not_to have_key("active_break")

      expect(clock_out_at("2026-12-07 08:10", shift_id: shift_id.to_i + 1000)).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "shift_mismatch", "worker_status" => "working")

      expect(start_break_at("2026-12-07 09:00")).to have_http_status(:created)
      brk = response.parsed_body.dig("break", "id")
      expect(clock_out_at("2026-12-07 09:05")).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "shift_on_break", "worker_status" => "on_break")
      expect(response.parsed_body.dig("active_break", "id")).to eq(brk)
      at("2026-12-07 09:06") { kiosk_post("clock/in", { action_key: "again-2" }) }
      expect(response.parsed_body).to include("code" => "already_clocked_in", "worker_status" => "on_break")
      expect(response.parsed_body.dig("active_break", "id")).to eq(brk)
    end

    it "says where the worker stands on the clock-out time and overlap refusals too" do
      earlier_id = clock_in_at("2026-12-07 08:00")
      at("2026-12-07 09:00") { expect(kiosk_post("clock/out", { action_key: "earlier-out" })).to have_http_status(:ok) }

      # A clock-in that runs into the earlier shift: clocked out, with the conflict.
      allow(TimekeepingShift).to receive(:overlapping_raw_or_effective_interval)
        .and_return(TimekeepingShift.unscoped.where(id: earlier_id))
      at("2026-12-07 09:30") do
        kiosk_post("clock/in", { action_key: "in-overlap", work_category_id: @category, assignment_version: @session&.dig("worker", "assignment_version") })
      end
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "overlapping_shift", "worker_status" => "clocked_out", "active_shift" => nil)
      expect(response.parsed_body.dig("conflicting_shift", "id")).to eq(earlier_id)
      allow(TimekeepingShift).to receive(:overlapping_raw_or_effective_interval).and_call_original

      shift_id = clock_in_at("2026-12-08 08:00")
      # A clock-out before its own clock-in.
      expect(clock_out_at("2026-12-08 07:55")).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "invalid_clock_out_time", "worker_status" => "working")
      expect(response.parsed_body.dig("active_shift", "id")).to eq(shift_id)

      # A clock-out that runs into the earlier shift: still working, with the conflict.
      allow(TimekeepingShift).to receive(:overlapping_raw_or_effective_interval)
        .and_return(TimekeepingShift.unscoped.where(id: earlier_id))
      expect(clock_out_at("2026-12-08 12:00")).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "overlapping_shift", "worker_status" => "working")
      expect(response.parsed_body.dig("active_shift", "id")).to eq(shift_id)
      expect(response.parsed_body.dig("conflicting_shift", "id")).to eq(earlier_id)
    end
  end
end
