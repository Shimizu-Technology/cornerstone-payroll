# frozen_string_literal: true

require "rails_helper"

# "I stopped earlier" on the shared tablet (AP-2b): the signed-in worker
# closes their open shift, and an open break, at the times they state,
# through the same Timekeeping::EarlierClockOut rules the phone's missed
# clock-out recovery uses. Always sent to a supervisor, never auto-approved.
# Dec 7, 2026 is a Monday.
RSpec.describe "Kiosk I stopped earlier", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Kiosk Stopped Earlier Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-stopped-earlier-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-stopped-earlier-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_kiosk_earlier_admin") }
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Luis", last_name: "Reyes") }
  let(:auth) { ->(_locked) { admin } }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "luis.earlier@demo-clock.example"
    travel_to(guam.local(2026, 12, 4, 9))
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    # Written for the opt-in mode: rest and lunch offered, relief asked (W-B1).
    BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(company)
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
      assignments = Timekeeping::Assignments.new
      @site = assignments.create_site!(company: company, params: { name: "Tamuning Clinic", code: "TAM" }, authorize: auth)[:id]
      assignments.assign_worker!(company: company, employee_id: employee.id,
        params: { site_ids: [ @site ], primary_site_id: @site }, authorize: auth)
    end
    @device = pair_kiosk!("Counter Tablet")
    @pin = assign_pin!(employee)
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

  def at(local, &block)
    travel_to(guam.parse(local), with_usec: true, &block)
  end

  # Sessions last 2 minutes, so every step signs in again at its own time.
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

  def clock_in_at(local)
    at(local) { expect(kiosk_post("clock/in", { action_key: "in-#{SecureRandom.hex(4)}" })).to have_http_status(:created) }
    response.parsed_body.dig("shift", "id")
  end

  def start_break_at(local, type)
    at(local) do
      expect(kiosk_post("breaks/start", { action_key: "bs-#{SecureRandom.hex(4)}", break_type: type })).to have_http_status(:created),
        response.body
    end
    response.parsed_body.dig("break", "id")
  end

  def stopped_earlier(shift_id, body, token: sign_in!)
    kiosk_post("shifts/#{shift_id}/stopped_earlier", body, token: token)
  end

  def iso(local)
    guam.parse(local).iso8601
  end

  describe "while working" do
    it "closes the shift at the stated time, for review, naming the tablet and session, and never auto-approves" do
      shift_id = clock_in_at("2026-12-07 08:00")
      expect(Timekeeping::AutoApproval).not_to receive(:evaluate_and_approve!)

      at("2026-12-07 18:05") do
        token = sign_in!
        expect(@session.dig("worker", "stop_earlier", "earliest_stop_at")).to eq(guam.parse("2026-12-07 08:00").iso8601(6))
        expect(@session.dig("worker", "stop_earlier")).not_to have_key("earliest_break_end_at")
        stopped_earlier(shift_id, { action_key: "se-1", clocked_out_at: iso("2026-12-07 16:30") }, token: token)
      end
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body).to include("action" => "stopped_earlier", "saved" => true, "status" => "completed", "undo_available" => false)
      expect(body.dig("stopped_earlier", "clocked_out_at")).to eq(iso("2026-12-07 16:30"))
      expect(body.dig("stopped_earlier", "reported_at")).to eq(iso("2026-12-07 18:05"))
      expect(body.dig("shift", "clocked_out_at")).to eq(iso("2026-12-07 16:30"))
      expect(body.dig("shift", "worked_seconds")).to eq(8.5 * 3600)
      expect(body["review_exceptions"].map { |row| row["exception_type"] }).to eq([ "stale_shift_review" ])

      in_company do
        shift = TimekeepingShift.find(shift_id)
        expect(shift).to have_attributes(status: "completed", clocked_out_at: guam.parse("2026-12-07 16:30"))
        punch = TimekeepingPunch.find_by!(shift_id: shift_id, punch_type: "clock_out")
        expect(punch).to have_attributes(capture_channel: "kiosk", kiosk_device_id: @device[:id].to_i, actor_user_id: nil,
          occurred_at: guam.parse("2026-12-07 16:30"), client_action_key: "se-1")
        expect(punch.kiosk_session_id).to be_present
        expect(punch.metadata).to include("stopped_earlier" => true, "site_name" => "Tamuning Clinic",
          "reported_at" => guam.parse("2026-12-07 18:05").utc.iso8601(6))

        action = TimekeepingClockAction.find_by!(action_key: "se-1")
        expect(action).to have_attributes(action_type: "clock_out", outcome_kind: "succeeded", capture_channel: "kiosk",
          kiosk_session_id: punch.kiosk_session_id, kiosk_device_id: @device[:id].to_i)

        review = TimekeepingShiftException.find_by!(shift_id: shift_id, exception_type: "stale_shift_review")
        expect(review).to have_attributes(capture_channel: "kiosk", authority_kind: "worker_report", actor_user_id: nil,
          kiosk_session_id: punch.kiosk_session_id, recorded_at: guam.parse("2026-12-07 18:05"))
        expect(review.metadata).to include("action_kind" => "clock_out", "worker_answer" => "stopped_earlier",
          "stated_clock_out_at" => iso("2026-12-07 16:30"), "reported_at" => iso("2026-12-07 18:05"))
        expect(review.reason).to include("stopped earlier")
        expect(review.metadata).not_to have_key("fully_relieved")
        expect(review.evidence_summary).not_to include("Break ended")

        expect(TimekeepingShiftReviewDecision.where(shift_id: shift_id)).to be_empty
        expect(TimekeepingRecoveryEvent.where(shift_id: shift_id)).to be_empty

        audit = AuditLog.where(record_type: "TimekeepingShift", record_id: shift_id, action: "timekeeping_kiosk#clock_out").sole
        expect(audit.metadata).to include("stopped_earlier" => true, "auto_approved" => false,
          "kiosk_device_id" => @device[:id].to_i, "kiosk_session_id" => punch.kiosk_session_id,
          "stated_clock_out_at" => guam.parse("2026-12-07 16:30").utc.iso8601(6),
          "review_exception_ids" => [ review.id ])
      end
    end

    it "tells the reviewer the worker entered the stop time, and when, and leaves a live clock-out as a kiosk punch" do
      in_company do
        group = TimekeepingReviewGroup.create!(company: company, name: "Front desk", status: "active", created_by_user: admin)
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: admin, status: "active",
          assigned_by_user: admin, assigned_at: Time.current)
        Timekeeping::Assignments.new.assign_worker!(company: company, employee_id: employee.id,
          params: { site_ids: [ @site ], primary_site_id: @site, review_group_id: group.id }, authorize: auth)
      end
      shift_id = clock_in_at("2026-12-07 08:00")
      at("2026-12-07 18:05") { stopped_earlier(shift_id, { action_key: "se-review", clocked_out_at: iso("2026-12-07 16:30") }) }
      live_id = clock_in_at("2026-12-08 08:00")
      at("2026-12-08 12:00") { expect(kiosk_post("clock/out", { action_key: "live-out" })).to have_http_status(:ok), response.body }
      next_day_id = clock_in_at("2026-12-09 08:00")
      at("2026-12-10 07:15") { stopped_earlier(next_day_id, { action_key: "se-next", clocked_out_at: iso("2026-12-09 17:00") }) }
      expect(response).to have_http_status(:ok), response.body

      read = lambda do |id|
        get "/api/v1/admin/timekeeping_reviews/shifts/#{id}", headers: admin_headers
        expect(response).to have_http_status(:ok), response.body
        shift = response.parsed_body.fetch("shift")
        [ shift["punches"].find { |row| row["punch_type"] == "clock_out" }, shift["history"].find { |row| row["kind"] == "clock_out" }, shift ]
      end
      at("2026-12-10 09:00") do
        punch, event, shift = read.call(shift_id)
        expect(punch).to include("occurred_at" => iso("2026-12-07 16:30"), "worker_entered_at" => iso("2026-12-07 18:05"))
        expect(event).to include("channel" => "worker", "summary" => "Worker-entered clock-out (recorded at 6:05 PM)")
        expect(shift["punches"].find { |row| row["punch_type"] == "clock_in" }["worker_entered_at"]).to be_nil

        punch, event = read.call(live_id)
        expect(punch["worker_entered_at"]).to be_nil
        expect(event).to include("channel" => "kiosk", "summary" => "Clock-out")

        _, event = read.call(next_day_id)
        expect(event["summary"]).to eq("Worker-entered clock-out (recorded at 7:15 AM on Thu, Dec 10)")
      end
    end

    it "replays the same key and request, and refuses the key with another request" do
      shift_id = clock_in_at("2026-12-07 08:00")
      at("2026-12-07 17:00") { stopped_earlier(shift_id, { action_key: "se-replay", clocked_out_at: iso("2026-12-07 16:00") }) }
      expect(response).to have_http_status(:ok)
      first = response.parsed_body

      at("2026-12-07 17:01") { stopped_earlier(shift_id, { action_key: "se-replay", clocked_out_at: iso("2026-12-07 16:00") }) }
      expect(response).to have_http_status(:ok)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body).to eq(first)

      at("2026-12-07 17:01") { stopped_earlier(shift_id, { action_key: "se-replay", clocked_out_at: iso("2026-12-07 15:00") }) }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("clock_action_key_reused")
      in_company do
        expect(TimekeepingPunch.where(shift_id: shift_id, punch_type: "clock_out").count).to eq(1)
        expect(TimekeepingShiftException.where(shift_id: shift_id).count).to eq(1)
      end
    end

    it "is never undone, even straight away" do
      shift_id = clock_in_at("2026-12-07 08:00")
      at("2026-12-07 17:00") do
        token = sign_in!
        stopped_earlier(shift_id, { action_key: "se-undo", clocked_out_at: iso("2026-12-07 17:00") }, token: token)
        expect(response).to have_http_status(:ok)
        kiosk_post("actions/se-undo/undo", {}, token: token)
      end
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("undo_not_available")
      in_company { expect(TimekeepingShift.find(shift_id).status).to eq("completed") }
    end

    it "refuses a time before clock-in, in the future, or after a recorded break as stored rejections that change nothing" do
      shift_id = clock_in_at("2026-12-07 08:00")
      break_id = start_break_at("2026-12-07 12:00", "paid_rest")
      at("2026-12-07 12:10") do
        expect(kiosk_post("breaks/end", { action_key: "be-1", break_id: break_id })).to have_http_status(:ok)
      end

      at("2026-12-07 17:00") do
        stopped_earlier(shift_id, { action_key: "se-early", clocked_out_at: iso("2026-12-07 07:59") })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "invalid_clock_out_time", "worker_status" => "working")

        stopped_earlier(shift_id, { action_key: "se-in-break", clocked_out_at: iso("2026-12-07 12:05") })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["error"]).to include("end of a recorded break")

        stopped_earlier(shift_id, { action_key: "se-future", clocked_out_at: iso("2026-12-07 17:01") })
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("future_recovery_time")

        stopped_earlier(shift_id, { action_key: "se-bad", clocked_out_at: "half past four" })
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_clock_out_time")

        # An impossible date is refused, never rolled to Dec 1; so is a time with no offset.
        stopped_earlier(shift_id, { action_key: "se-nov31", clocked_out_at: "2026-11-31T16:00:00+10:00" })
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_clock_out_time")
        stopped_earlier(shift_id, { action_key: "se-no-offset", clocked_out_at: "2026-12-07T16:00:00" })
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_clock_out_time")

        stopped_earlier(shift_id, { action_key: "se-break-details", clocked_out_at: iso("2026-12-07 16:00"),
                                    break_ended_at: iso("2026-12-07 15:00") })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("no_active_break")
      end

      in_company do
        expect(TimekeepingShift.find(shift_id).status).to eq("working")
        expect(TimekeepingPunch.where(shift_id: shift_id, punch_type: "clock_out")).to be_empty
        expect(TimekeepingShiftException.where(shift_id: shift_id)).to be_empty
        expect(TimekeepingClockAction.where(action_key: %w[se-early se-in-break se-break-details]).pluck(:outcome_kind).uniq)
          .to eq([ "rejected" ])
        expect(TimekeepingClockAction.where(action_key: %w[se-future se-bad se-nov31 se-no-offset])).to be_empty
      end
    end

    it "refuses an overlapping shift, a changed shift and a worker who isn't clocked in" do
      earlier_id = clock_in_at("2026-12-07 08:00")
      at("2026-12-07 09:00") { expect(kiosk_post("clock/out", { action_key: "earlier-out" })).to have_http_status(:ok) }
      shift_id = clock_in_at("2026-12-08 08:00")

      at("2026-12-08 17:00") do
        stopped_earlier(earlier_id, { action_key: "se-mismatch", clocked_out_at: iso("2026-12-08 16:00") })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("shift_mismatch")

        # Stands in for an earlier shift whose corrected end runs into this one.
        allow(TimekeepingShift).to receive(:overlapping_raw_or_effective_interval)
          .and_return(TimekeepingShift.unscoped.where(id: earlier_id))
        stopped_earlier(shift_id, { action_key: "se-overlap", clocked_out_at: iso("2026-12-08 16:00") })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("overlapping_shift")
        expect(response.parsed_body.dig("conflicting_shift", "id")).to eq(earlier_id)
      end
      in_company { expect(TimekeepingShift.find(shift_id).status).to eq("working") }

      allow(TimekeepingShift).to receive(:overlapping_raw_or_effective_interval).and_call_original
      at("2026-12-08 17:00") { expect(kiosk_post("clock/out", { action_key: "real-out" })).to have_http_status(:ok) }
      at("2026-12-08 17:01") { stopped_earlier(shift_id, { action_key: "se-out", clocked_out_at: iso("2026-12-08 16:00") }) }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "not_clocked_in", "worker_status" => "clocked_out")
    end

    it "refuses a stop time in a locked period and writes nothing" do
      shift_id = clock_in_at("2026-12-07 08:00")
      in_company do
        TimekeepingPeriodLock.create!(company: company, starts_on: Date.new(2026, 12, 7), ends_on: Date.new(2026, 12, 7), status: "locked",
          lock_reason: "Reviewed", locked_by_user: admin, locked_at: Time.current, action_key: "ap2b-lock-dec-7", request_fingerprint: "f" * 64)
      end
      at("2026-12-08 07:00") { stopped_earlier(shift_id, { action_key: "se-locked", clocked_out_at: iso("2026-12-07 17:00") }) }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("period_locked")
      in_company do
        expect(TimekeepingShift.find(shift_id).status).to eq("working")
        expect(TimekeepingClockAction.where(action_key: "se-locked")).to be_empty
      end
    end

    it "needs the kiosk switch on, a paired tablet and a live session" do
      shift_id = clock_in_at("2026-12-07 08:00")
      at("2026-12-07 17:00") do
        token = sign_in!
        post "/api/v1/kiosk/shifts/#{shift_id}/stopped_earlier",
          params: { action_key: "se-nodevice", clocked_out_at: iso("2026-12-07 16:00") }.to_json,
          headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => "nope", "X-Kiosk-Session-Token" => token }
        expect(response).to have_http_status(:unauthorized)

        stopped_earlier(shift_id, { action_key: "se-nosession", clocked_out_at: iso("2026-12-07 16:00") }, token: "stale")
        expect(response).to have_http_status(:unauthorized)

        stopped_earlier(shift_id, { action_key: "se-ids", clocked_out_at: iso("2026-12-07 16:00"), employee_id: employee.id }, token: token)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("forbidden_kiosk_identifiers")

        in_company do
          latest = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::Kiosk::SWITCH_KEY)
          ModuleSwitch.turn_off!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: latest.id, reason: "Pause kiosk")
        end
        stopped_earlier(shift_id, { action_key: "se-off", clocked_out_at: iso("2026-12-07 16:00") }, token: token)
        expect(response).to have_http_status(:not_found)
      end
      in_company { expect(TimekeepingShift.find(shift_id).status).to eq("working") }
    end
  end

  describe "on a break" do
    it "saves an unanswered lunch unpaid by company policy when the company doesn't ask (W-B1)" do
      BreakPolicyHelpers.policy_settings!(company, meal_relief_question: false)
      shift_id = clock_in_at("2026-12-07 08:00")
      break_id = start_break_at("2026-12-07 12:00", "unpaid_meal")
      at("2026-12-07 17:00") do
        stopped_earlier(shift_id, { action_key: "se-policy", clocked_out_at: iso("2026-12-07 16:00"), break_id: break_id,
                                    break_ended_at: iso("2026-12-07 12:40") })
        expect(response).to have_http_status(:ok), response.body
      end
      TenantScope.with_company(company.id) do
        expect(TimekeepingBreak.find(break_id)).to have_attributes(paid: false, fully_relieved: true, meal_relief_source: "company_policy")
      end
    end

    it "ends a lunch at its stated end, asks the meal question first, and closes the shift at the stated stop" do
      shift_id = clock_in_at("2026-12-07 08:00")
      break_id = start_break_at("2026-12-07 12:00", "unpaid_meal")

      at("2026-12-07 17:00") do
        token = sign_in!
        expect(@session.dig("worker", "stop_earlier")).to eq(
          "earliest_stop_at" => guam.parse("2026-12-07 12:00").iso8601(6),
          "earliest_break_end_at" => guam.parse("2026-12-07 12:00").iso8601(6)
        )
        stopped_earlier(shift_id, { action_key: "se-lunch-noanswer", clocked_out_at: iso("2026-12-07 16:00"), break_id: break_id,
                                    break_ended_at: iso("2026-12-07 12:40") }, token: token)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("meal_relief_required")

        stopped_earlier(shift_id, { action_key: "se-lunch-nobreak", clocked_out_at: iso("2026-12-07 16:00") }, token: token)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "active_break_end_required", "worker_status" => "on_break")

        stopped_earlier(shift_id, { action_key: "se-lunch-late-end", clocked_out_at: iso("2026-12-07 16:00"), break_id: break_id,
                                    break_ended_at: iso("2026-12-07 16:30"), fully_relieved: true }, token: token)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("invalid_break_time")

        stopped_earlier(shift_id, { action_key: "se-lunch-before", clocked_out_at: iso("2026-12-07 16:00"), break_id: break_id,
                                    break_ended_at: iso("2026-12-07 11:59"), fully_relieved: true }, token: token)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("invalid_break_time")

        stopped_earlier(shift_id, { action_key: "se-lunch", clocked_out_at: iso("2026-12-07 16:00"), break_id: break_id,
                                    break_ended_at: iso("2026-12-07 12:40"), fully_relieved: true }, token: token)
      end
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body.dig("stopped_earlier", "break_ended_at")).to eq(iso("2026-12-07 12:40"))
      expect(body.dig("stopped_earlier", "break")).to include("id" => break_id.to_s, "paid" => false, "qualifying_unpaid_meal" => true)

      in_company do
        brk = TimekeepingBreak.find(break_id)
        expect(brk).to have_attributes(status: "completed", ended_at: guam.parse("2026-12-07 12:40"), end_capture_channel: "kiosk",
          fully_relieved: true, paid: false, end_action_key: "se-lunch")
        shift = TimekeepingShift.find(shift_id)
        expect(shift).to have_attributes(status: "completed", clocked_out_at: guam.parse("2026-12-07 16:00"),
          worked_seconds: (8 * 3600) - (40 * 60), unpaid_break_seconds: 40 * 60)
        review = TimekeepingShiftException.find_by!(shift_id: shift_id, exception_type: "stale_shift_review")
        expect(review.metadata).to include("action_kind" => "break_end_clock_out", "break_id" => break_id.to_s,
          "worker_answer" => "stopped_earlier", "stated_break_ended_at" => iso("2026-12-07 12:40"), "fully_relieved" => true)
        expect(review.evidence_summary).to include("Break ended at a stated 12:40 PM; fully off duty: yes.")
        audit = AuditLog.where(record_type: "TimekeepingShift", record_id: shift_id, action: "timekeeping_kiosk#clock_out").sole
        expect(audit.metadata).to include("active_break_id" => break_id.to_i, "fully_relieved" => true,
          "stated_break_ended_at" => guam.parse("2026-12-07 12:40").utc.iso8601(6))
        expect(TimekeepingShiftReviewDecision.where(shift_id: shift_id)).to be_empty
      end
    end

    it "keeps a long break paid with its own review, and refuses relief on an on-duty meal" do
      shift_id = clock_in_at("2026-12-07 08:00")
      break_id = start_break_at("2026-12-07 12:00", "paid_rest")
      at("2026-12-07 17:00") do
        stopped_earlier(shift_id, { action_key: "se-rest", clocked_out_at: iso("2026-12-07 16:00"), break_id: break_id,
                                    break_ended_at: iso("2026-12-07 14:00") })
      end
      expect(response).to have_http_status(:ok), response.body
      types = response.parsed_body["review_exceptions"].map { |row| row["exception_type"] }
      expect(types).to contain_exactly("long_break_review", "stale_shift_review")
      in_company { expect(TimekeepingBreak.find(break_id)).to have_attributes(paid: true, ended_at: guam.parse("2026-12-07 14:00")) }

      in_company do
        Timekeeping::PolicySettings.update!(company: company, actor: admin, expected_version: 1,
          attributes: { break_types: %w[paid_rest unpaid_meal on_duty_meal] })
      end
      next_shift = clock_in_at("2026-12-08 08:00")
      duty_break = start_break_at("2026-12-08 12:00", "on_duty_meal")
      at("2026-12-08 17:00") do
        stopped_earlier(next_shift, { action_key: "se-duty", clocked_out_at: iso("2026-12-08 16:00"), break_id: duty_break,
                                      break_ended_at: iso("2026-12-08 12:30"), fully_relieved: true })
      end
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_break_relief")
    end
  end
end
