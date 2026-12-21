# frozen_string_literal: true

require "rails_helper"

# Kiosk mid-shift work switch (AP-2, AIRE parity): the shared tablet changes
# the signed-in worker's work category through CategorySwitches.record!, as a
# kiosk row that names the tablet and session and no user. Dark unless clock
# rules are available. Dec 7, 2026 is a Monday.
RSpec.describe "Kiosk work category switch", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Kiosk Switch Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-switch-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-switch-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_kiosk_switch_admin") }
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Luis", last_name: "Reyes") }
  let(:auth) { ->(_locked) { admin } }
  let(:assignments) { Timekeeping::Assignments.new }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "luis.switch@demo-clock.example"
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
      # Clock rules (and with them work switches) read the phone clock switch.
      unless ModuleSwitch.on?(company, Timekeeping::ClockRules::SWITCH_KEY)
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::ClockRules::SWITCH_KEY, actor: admin, expected_id: nil)
      end
      @site = assignments.create_site!(company: company, params: { name: "Tamuning Clinic", code: "TAM" }, authorize: auth)[:id]
      @category = assignments.create_work_category!(company: company, params: { name: "Line cook", code: "LC" }, authorize: auth)[:id]
      @other_category = assignments.create_work_category!(company: company, params: { name: "Prep", code: "PR" }, authorize: auth)[:id]
      @unassigned = assignments.create_work_category!(company: company, params: { name: "Dish", code: "DS" }, authorize: auth)[:id]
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

  def switch_at(local, shift_id, category, key: "sw-#{SecureRandom.hex(4)}", token: nil)
    at(local) do
      token ||= sign_in!
      kiosk_post("shifts/#{shift_id}/category_switches", { action_key: key, work_category_id: category }, token: token)
    end
  end

  def iso(local)
    guam.parse(local).iso8601
  end

  def switches
    in_company { TimekeepingWorkCategorySwitch.where(company_id: company.id).order(:sequence_number).to_a }
  end

  it "offers Switch work on sign-in with the current category and the segment start" do
    clock_in_at("2026-12-07 08:00")
    at("2026-12-07 08:30") { sign_in! }
    expect(@session.dig("worker", "work_switch")).to eq(
      "current_work_category" => { "id" => @category.to_s, "name" => "Line cook" },
      "segment_started_at" => iso("2026-12-07 08:00"),
      "min_segment_seconds" => 60
    )
  end

  it "saves a kiosk switch naming the tablet and session, audited, and replays its key" do
    shift_id = clock_in_at("2026-12-07 08:00")
    saved = switch_at("2026-12-07 10:00", shift_id, @other_category, key: "kiosk-switch-1")
    expect(saved).to have_http_status(:created), saved.body
    body = saved.parsed_body
    expect(body).to include("action" => "switch_work_category", "action_key" => "kiosk-switch-1", "saved" => true)
    expect(body["switch"]).to include("to_work_category_name" => "Prep", "from_work_category_name" => "Line cook",
      "capture_channel" => "kiosk", "switched_at" => iso("2026-12-07 10:00"))
    expect(body.dig("work_switch", "current_work_category")).to eq("id" => @other_category.to_s, "name" => "Prep")
    expect(body.dig("work_switch", "segment_started_at")).to eq(iso("2026-12-07 10:00"))

    row = switches.sole
    session_id = in_company { TimekeepingKioskSession.where(company_id: company.id).order(:id).last.id }
    expect(row).to have_attributes(capture_channel: "kiosk", actor_user_id: nil, employee_account_link_id: nil,
      kiosk_device_id: @device[:id].to_i, kiosk_session_id: session_id, employee_id: employee.id, shift_id: shift_id.to_i)
    audit = in_company { AuditLog.where(company_id: company.id, action: "timekeeping_shift#kiosk_switch_work_category").sole }
    expect(audit.user_id).to be_nil
    expect(audit.metadata).to include("switch_id" => row.id, "capture_channel" => "kiosk", "kiosk_device_id" => @device[:id].to_i,
      "kiosk_session_id" => session_id, "to_work_category_id" => @other_category)

    at("2026-12-07 10:00:20") do
      token = sign_in!
      kiosk_post("shifts/#{shift_id}/category_switches", { action_key: "kiosk-switch-1", work_category_id: @other_category }, token: token)
      expect(response).to have_http_status(:created)
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body).to eq(body)
      kiosk_post("shifts/#{shift_id}/category_switches", { action_key: "kiosk-switch-1", work_category_id: @category }, token: token)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("clock_action_key_reused")
    end
    expect(switches.size).to eq(1)
  end

  # AP-2b: "I stopped earlier" can't end the shift before its last work switch.
  it "refuses an earlier stop before the last switch and offers the switch time as the earliest stop" do
    shift_id = clock_in_at("2026-12-07 08:00")
    expect(switch_at("2026-12-07 10:00", shift_id, @other_category)).to have_http_status(:created)
    at("2026-12-07 15:00") do
      token = sign_in!
      expect(@session.dig("worker", "stop_earlier", "earliest_stop_at")).to eq(guam.parse("2026-12-07 10:00").iso8601(6))
      kiosk_post("shifts/#{shift_id}/stopped_earlier", { action_key: "se-before-switch", clocked_out_at: iso("2026-12-07 09:59") },
        token: token)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("last work category switch")
      kiosk_post("shifts/#{shift_id}/stopped_earlier", { action_key: "se-after-switch", clocked_out_at: iso("2026-12-07 14:00") },
        token: token)
      expect(response).to have_http_status(:ok), response.body
    end
    in_company { expect(TimekeepingShift.find(shift_id).clocked_out_at).to eq(guam.parse("2026-12-07 14:00")) }
  end

  it "waits out the first minute of each segment" do
    shift_id = clock_in_at("2026-12-07 08:00")
    switch_at("2026-12-07 08:00:59", shift_id, @other_category)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("segment_too_short")
    expect(switch_at("2026-12-07 08:01", shift_id, @other_category)).to have_http_status(:created)
    expect(switch_at("2026-12-07 08:01:30", shift_id, @category).parsed_body["code"]).to eq("segment_too_short")
    expect(switch_at("2026-12-07 08:02", shift_id, @category)).to have_http_status(:created)
    expect(switches.map(&:sequence_number)).to eq([ 1, 2 ])
  end

  it "takes only another assigned, active category" do
    shift_id = clock_in_at("2026-12-07 08:00")
    expect(switch_at("2026-12-07 09:00", shift_id, @category).parsed_body["code"]).to eq("same_work_category")
    expect(switch_at("2026-12-07 09:00", shift_id, @unassigned).parsed_body["code"]).to eq("work_category_not_assigned")
    expect(switch_at("2026-12-07 09:00", shift_id, "abc").parsed_body["code"]).to eq("invalid_work_category")
    expect(switches).to be_empty
  end

  it "refuses on a break, with no open shift, and for another shift" do
    shift_id = clock_in_at("2026-12-07 08:00")
    expect(switch_at("2026-12-07 09:00", shift_id.to_i + 1, @other_category).parsed_body["code"]).to eq("shift_mismatch")
    expect(start_break_at("2026-12-07 09:00", "paid_rest")).to have_http_status(:created)
    switch_at("2026-12-07 09:05", shift_id, @other_category)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("on_break")
    expect(end_break_at("2026-12-07 09:10")).to have_http_status(:ok)
    expect(clock_out_at("2026-12-07 12:00")).to have_http_status(:ok)
    expect(switch_at("2026-12-07 12:05", shift_id, @other_category).parsed_body["code"]).to eq("not_clocked_in")
    expect(switches).to be_empty
  end

  it "offers no switch on a break, and an undone break hands it back in the undo response" do
    clock_in_at("2026-12-07 08:00")
    expect(start_break_at("2026-12-07 09:00", "paid_rest")).to have_http_status(:created)
    at("2026-12-07 09:01") { sign_in! }
    expect(@session.dig("worker", "status")).to eq("on_break")
    expect(@session.dig("worker", "work_switch")).to be_nil
    expect(end_break_at("2026-12-07 09:15")).to have_http_status(:ok)

    at("2026-12-07 10:00") do
      token = sign_in!
      kiosk_post("breaks/start", { action_key: "bs-undo", break_type: "paid_rest" }, token: token)
      expect(response).to have_http_status(:created), response.body
      travel 4.seconds
      post "/api/v1/kiosk/actions/bs-undo/undo", params: {}.to_json, headers: {
        "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => @device[:token], "X-Kiosk-Session-Token" => token
      }
    end
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("undone" => true, "undone_action" => "break_start")
    expect(response.parsed_body.dig("worker", "status")).to eq("working")
    expect(response.parsed_body.dig("worker", "work_switch")).to include(
      "current_work_category" => { "id" => @category.to_s, "name" => "Line cook" }, "min_segment_seconds" => 60
    )
  end

  # The fence holds Phone clock open, so an Off from record! means clock rules
  # closed meanwhile; module_switched_off would make the tablet unpair itself.
  it "answers work_switch_unavailable, not module_switched_off, when clock rules closes mid-switch" do
    shift_id = clock_in_at("2026-12-07 08:00")
    allow(Timekeeping::CategorySwitches).to receive(:record!)
      .and_raise(ModuleSwitch::Off, "Work category switches are off for this company")
    switch_at("2026-12-07 09:00", shift_id, @other_category)
    expect(response).to have_http_status(:not_found), response.body
    expect(response.parsed_body["code"]).to eq("work_switch_unavailable")
    expect(switches).to be_empty
    expect(in_company { TimekeepingKioskDevice.find(@device[:id]).status }).to eq("paired")
  end

  it "stays dark where clock rules are unavailable" do
    shift_id = clock_in_at("2026-12-07 08:00")
    allow(Timekeeping::ClockRules).to receive(:available?).and_return(false)
    at("2026-12-07 09:00") { sign_in! }
    expect(@session.dig("worker", "work_switch")).to be_nil
    switch_at("2026-12-07 09:00", shift_id, @other_category)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body["code"]).to eq("work_switch_unavailable")
    expect(switches).to be_empty
  end

  it "needs the worker's own live session on a paired tablet, and takes no identifiers in the body" do
    shift_id = clock_in_at("2026-12-07 08:00")
    at("2026-12-07 09:00") do
      post "/api/v1/kiosk/shifts/#{shift_id}/category_switches", params: { action_key: "x1", work_category_id: @other_category }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => @device[:token] }
      expect(response).to have_http_status(:unauthorized)
      post "/api/v1/kiosk/shifts/#{shift_id}/category_switches", params: { action_key: "x2", work_category_id: @other_category }.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => "nope", "X-Kiosk-Session-Token" => sign_in! }
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("kiosk_device_unauthorized")
      kiosk_post("shifts/#{shift_id}/category_switches", { action_key: "x3", work_category_id: @other_category, employee_id: employee.id })
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("forbidden_kiosk_identifiers")
      kiosk_post("shifts/#{shift_id}/category_switches", { action_key: "x4", work_category_id: @other_category },
        token: sign_in!).then { |res| expect(res).to have_http_status(:created) }
    end
    # Staff bearer tokens are refused on kiosk routes.
    post "/api/v1/kiosk/shifts/#{shift_id}/category_switches", params: { action_key: "x5", work_category_id: @category }.to_json,
      headers: admin_headers.merge("X-Kiosk-Device-Token" => @device[:token])
    expect(response).to have_http_status(:forbidden)
    expect(switches.size).to eq(1)
  end

  it "refuses after a manager locks every time clock" do
    shift_id = clock_in_at("2026-12-07 08:00")
    at("2026-12-07 09:00") do
      token = sign_in!
      post "/api/v1/admin/timekeeping_kiosks/lock_all", params: { reason: "Audit" }.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok)
      kiosk_post("shifts/#{shift_id}/category_switches", { action_key: "locked", work_category_id: @other_category }, token: token)
      expect(response).to have_http_status(:unauthorized)
    end
    expect(switches).to be_empty
  end

  describe "the database" do
    def insert_switch!(**attributes)
      shift_id = clock_in_at("2026-12-07 08:00")
      in_company do
        shift = TimekeepingShift.find(shift_id)
        TimekeepingWorkCategorySwitch.transaction(requires_new: true) do
          TimekeepingWorkCategorySwitch.insert!({
            company_id: company.id, clock_subject_id: shift.clock_subject_id, shift_id: shift.id, employee_id: employee.id,
            sequence_number: 1, from_work_category_id: @category, to_work_category_id: @other_category,
            to_work_category_name: "Prep", switched_at: guam.parse("2026-12-07 09:00"), work_date: Date.new(2026, 12, 7),
            timezone: "Pacific/Guam", client_action_key: "db-#{SecureRandom.hex(4)}", request_fingerprint: "a" * 64,
            created_at: Time.current
          }.merge(attributes))
        end
      end
    end

    it "refuses a non-kiosk switch with no user, and a kiosk switch that names a user or no tablet" do
      expect { insert_switch!(capture_channel: "manual_recovery", reason: "Missed", actor_user_id: nil) }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_category_switches_non_kiosk_check/)
    end

    it "refuses a phone switch with no user" do
      expect { insert_switch!(capture_channel: "phone", actor_user_id: nil) }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_category_switches_(non_kiosk|phone_link)_check/)
    end

    it "refuses a non-kiosk switch that names a tablet" do
      expect { insert_switch!(capture_channel: "manual_recovery", reason: "Missed", actor_user_id: admin.id, kiosk_device_id: @device[:id]) }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_category_switches_non_kiosk_check/)
    end

    it "refuses a kiosk switch that names a user" do
      session = at("2026-12-07 08:30") { sign_in! } && in_company { TimekeepingKioskSession.order(:id).last }
      expect { insert_switch!(capture_channel: "kiosk", actor_user_id: admin.id, kiosk_device_id: @device[:id], kiosk_session_id: session.id) }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_category_switches_kiosk_check/)
    end

    it "refuses a kiosk switch with no tablet or session" do
      expect { insert_switch!(capture_channel: "kiosk") }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_category_switches_kiosk_check/)
    end
  end
end
