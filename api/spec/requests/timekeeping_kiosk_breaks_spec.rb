# frozen_string_literal: true

require "rails_helper"

# p1.08 B3 kiosk breaks, review exceptions and the long-break pay rule
# (spec 4.19, 8.6, 8.11, 8.14, 11.3 B3).
RSpec.describe "Kiosk breaks and review exceptions", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Kiosk Breaks Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-breaks-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-breaks-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_kiosk_breaks_admin") }
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Luis", last_name: "Reyes") }
  let(:auth) { ->(_locked) { admin } }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "luis.breaks@demo-clock.example"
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

    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      assignments = Timekeeping::Assignments.new
      @site = assignments.create_site!(company: company, params: { name: "Tamuning Clinic", code: "TAM" }, authorize: auth)[:id]
      assignments.assign_worker!(company: company, employee_id: employee.id,
        params: { site_ids: [ @site ], primary_site_id: @site }, authorize: auth)
    end
    @device = pair_kiosk!("Counter Tablet")
    @pin = assign_pin!(employee)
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

  def at(local, usec: 0, &block)
    instant = guam.parse(local) + Rational(usec, 1_000_000)
    travel_to(instant, with_usec: true, &block)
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

  def start_break_at(local, type = "unpaid_meal", key: "bs-#{SecureRandom.hex(4)}", **body)
    at(local) do
      expect(kiosk_post("breaks/start", { action_key: key, break_type: type }.merge(body))).to have_http_status(:created), response.body
    end
    response.parsed_body.dig("break", "id")
  end

  def end_break_at(local, usec: 0, **body)
    at(local, usec: usec) { kiosk_post("breaks/end", { action_key: "be-#{SecureRandom.hex(4)}" }.merge(body)) }
  end

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def break_row(id)
    in_company { TimekeepingBreak.find(id) }
  end

  def reviews(type = nil)
    in_company do
      scope = TimekeepingShiftException.where(company_id: company.id)
      scope = scope.where(exception_type: type) if type
      scope.order(:id).to_a
    end
  end

  # Spec 8.11: no completed break over its limit is unpaid, and each has
  # exactly one long_break_review naming it.
  def expect_long_break_invariant!
    in_company do
      TimekeepingBreak.where(company_id: company.id).completed.find_each do |brk|
        next unless Timekeeping::LongBreakRule.long?(break_type: brk.break_type, started_at: brk.started_at, ended_at: brk.ended_at,
          policy: Timekeeping::PolicySettings.for(company))

        expect(brk.paid).to be(true), "break #{brk.id} over its limit saved unpaid"
        expect(brk.qualifying_unpaid_meal).to be(false)
        named = TimekeepingShiftException.where(company_id: company.id, exception_type: "long_break_review")
          .where("metadata ->> 'break_id' = ?", brk.id.to_s)
        expect(named.count).to eq(1), "break #{brk.id} has #{named.count} long_break_review rows"
      end
    end
  end

  describe "start and end" do
    it "records minimum 0 at start and guards the snapshot and pay against direct writes" do
      in_company { BreakPolicyHelpers.policy_settings!(company, rest_break_minutes: 20) }
      clock_in_at("2026-12-08 07:00")
      id = start_break_at("2026-12-08 08:00")
      expect(@session.fetch("worker")).to include("rest_break_minutes" => 20)
      expect(@session.fetch("worker")).not_to have_key("minimum_unpaid_meal_minutes")
      expect(response.parsed_body.dig("break", "minimum_unpaid_meal_seconds")).to eq(0)
      in_company do
        row = TimekeepingBreak.find(id)
        expect { row.update!(minimum_unpaid_meal_seconds: 1800) }.to raise_error(ActiveRecord::ReadonlyAttributeError)
        expect(row.update(paid: false)).to be(false)
        expect(row.errors[:paid]).to be_present
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            TimekeepingBreak.insert_all!([ row.attributes.except("id").merge("start_action_key" => "unpaid-active") ])
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /timekeeping_breaks_compensation_check/)
        attrs = { status: "completed", ended_at: row.started_at + 35.minutes, duration_seconds: 2100, end_work_date: row.start_work_date,
          fully_relieved: false, end_action_key: "forged", paid: false, qualifying_unpaid_meal: true }
        [ attrs, attrs.merge(minimum_unpaid_meal_seconds: 1800) ].each do |values|
          expect do
            ApplicationRecord.transaction(requires_new: true) { TimekeepingBreak.where(id: id).update_all(values) }
          end.to raise_error(ActiveRecord::StatementInvalid, /PG::CheckViolation/)
        end
      end
      end_break_at("2026-12-08 08:15", fully_relieved: true)
      expect(response.parsed_body.fetch("break")).to include("paid" => false, "minimum_unpaid_meal_seconds" => 0)
    end

    it "requires a relief answer for a lunch of any length when asked, and pays on-duty meals" do
      in_company do
        Timekeeping::PolicySettings.update!(company: company, actor: admin, expected_version: 1,
          attributes: { break_types: %w[unpaid_meal on_duty_meal] })
      end
      clock_in_at("2026-12-08 07:00")
      start_break_at("2026-12-08 08:00")
      end_break_at("2026-12-08 08:05")
      expect(response.parsed_body["code"]).to eq("meal_relief_required")
      expect(response.parsed_body["error"] || response.parsed_body["message"]).to eq("Answer whether you did any work on your break.")
      expect(response.parsed_body.dig("active_break", "minimum_unpaid_meal_seconds")).to eq(0)
      end_break_at("2026-12-08 08:05", fully_relieved: true)
      expect(response.parsed_body.dig("break", "paid")).to be(false)
      start_break_at("2026-12-08 09:00", "on_duty_meal")
      end_break_at("2026-12-08 09:50")
      expect(response.parsed_body.dig("break", "paid")).to be(true)
    end

    %w[paid_rest unpaid_meal].each do |type|
      it "starts and ends a #{type}, records kiosk evidence, and replays" do
        shift_id = clock_in_at("2026-12-08 08:00")
        break_id = start_break_at("2026-12-08 10:00", type, key: "start-#{type}")
        expect(response.parsed_body).to include("action" => "break_start", "status" => "on_break", "saved" => true)
        brk = break_row(break_id)
        expect(brk).to have_attributes(capture_channel: "kiosk", actor_user_id: nil, employee_account_link_id: nil,
          kiosk_device_id: @device[:id].to_i, paid: true, fully_relieved: nil)

        # Asked here (meal_relief_question on), so the lunch carries an answer: "I worked" keeps it paid.
        relief = type == "unpaid_meal" ? { fully_relieved: false } : {}
        end_break_at("2026-12-08 10:10", action_key: "end-#{type}", shift_id: shift_id, break_id: break_id, **relief)
        expect(response).to have_http_status(:ok), response.body
        body = response.parsed_body
        expect(body).to include("action" => "break_end", "status" => "working", "review_exceptions" => [])
        expect(body["break"]).to include("duration_seconds" => 600, "paid" => true, "qualifying_unpaid_meal" => false)
        expect(break_row(break_id)).to have_attributes(status: "completed", end_capture_channel: "kiosk")

        in_company do
          actions = TimekeepingClockAction.where(company_id: company.id, capture_channel: "kiosk").order(:id)
          expect(actions.map(&:action_type)).to include("break_start", "break_end")
          expect(AuditLog.where(company_id: company.id, action: %w[timekeeping_kiosk#break_start timekeeping_kiosk#break_end]).count).to eq(2)
        end

        # Replay returns the stored result; the same key with another body is refused.
        at("2026-12-08 10:11") do
          kiosk_post("breaks/end", { action_key: "end-#{type}", shift_id: shift_id, break_id: break_id, **relief })
          expect(response).to have_http_status(:ok)
          expect(response.headers["X-Idempotent-Replay"]).to eq("true")
          expect(response.parsed_body).to eq(body)
          kiosk_post("breaks/end", { action_key: "end-#{type}", shift_id: shift_id, break_id: break_id, fully_relieved: true })
          expect(response).to have_http_status(:conflict)
          expect(response.parsed_body["code"]).to eq("clock_action_key_reused")
        end
      end
    end

    it "refuses a break type the company doesn't offer, and an on-duty meal" do
      clock_in_at("2026-12-08 08:00")
      put "/api/v1/admin/timekeeping_kiosks/settings", params: { break_types: [ "paid_rest" ] }.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      at("2026-12-08 10:00") do
        expect(kiosk_post("breaks/start", { action_key: "meal-off", break_type: "unpaid_meal" })).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("break_type_not_allowed")
        expect(kiosk_post("breaks/start", { action_key: "on-duty", break_type: "on_duty_meal" })).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("break_type_not_allowed")
      end
      in_company { expect(TimekeepingBreak.count).to eq(0) }
    end

    it "shows the active break and break types at sign-in, and every 409 on a break carries the break" do
      clock_in_at("2026-12-08 08:00")
      at("2026-12-08 08:01") do
        sign_in!
        expect(@session.dig("worker", "break_types")).to eq(%w[paid_rest unpaid_meal])
        expect(@session.dig("worker", "active_break")).to be_nil
      end
      break_id = start_break_at("2026-12-08 11:00")
      at("2026-12-08 11:20") do
        sign_in!
        expect(@session.dig("worker", "active_break")).to include("id" => break_id, "break_type" => "unpaid_meal",
          "open_check" => { "state" => "ok" })
      end
      at("2026-12-08 12:35") do
        sign_in!
        expect(@session.dig("worker", "active_break", "open_check")).to eq(
          "state" => "long", "open_seconds" => 5700, "threshold_seconds" => 5400
        )
        kiosk_post("breaks/start", { action_key: "again", break_type: "paid_rest" })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "already_on_break", "worker_status" => "on_break")
        expect(response.parsed_body.dig("active_break", "id")).to eq(break_id)
        expect(response.parsed_body["active_shift"]).to be_present
        kiosk_post("clock/out", { action_key: "out-on-break" })
        expect(response.parsed_body).to include("code" => "shift_on_break")
        expect(response.parsed_body.dig("active_break", "open_check", "state")).to eq("long")
      end
      end_break_at("2026-12-08 12:40", clock_out: true)
      at("2026-12-08 12:41") do
        kiosk_post("breaks/end", { action_key: "not-on-break" })
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "not_clocked_in", "worker_status" => "clocked_out")
      end
    end

    it "ends a break started on the phone, with end_capture_channel kiosk" do
      worker = create(:user, role: :portal_employee, organization: organization, company: company, name: "Luis Reyes",
        email: "luis.breaks@demo-clock.example", clerk_id: "user_kiosk_breaks_luis")
      link = EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active")
      phone = -> { bearer(worker.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json") }
      at("2026-12-08 08:00") do
        post "/api/v1/employee/clock/in", params: { action_key: "phone-in" }.to_json, headers: phone.call
        expect(response).to have_http_status(:created), "#{response.status} #{response.body}"
      end
      at("2026-12-08 10:00") do
        post "/api/v1/employee/clock/breaks/start", params: { action_key: "phone-rest", break_type: "paid_rest" }.to_json, headers: phone.call
        expect(response).to have_http_status(:created), response.body
      end
      break_id = response.parsed_body.dig("break", "id")
      end_break_at("2026-12-08 10:12", break_id: break_id)
      expect(response).to have_http_status(:ok), response.body
      expect(break_row(break_id)).to have_attributes(capture_channel: "phone", end_capture_channel: "kiosk", status: "completed")
    end
  end

  describe "the meal rule at any length (Dec 26, 2026)" do
    it "makes a relieved lunch of 1, 19, 20, 29:59 or 30 minutes unpaid and qualifying, and pays relief false" do
      clock_in_at("2026-12-08 07:00")
      cases = [
        [ "08:00", "08:01:00", { fully_relieved: true }, false ],
        [ "08:10", "08:29:00", { fully_relieved: true }, false ],
        [ "08:30", "08:50:00", { fully_relieved: true }, false ],
        [ "09:00", "09:29:59", { fully_relieved: true }, false ],
        [ "09:40", "10:10:00", { fully_relieved: true }, false ],
        [ "10:20", "10:40:00", { fully_relieved: false }, true ]
      ]
      cases.each do |start, finish, body, paid|
        break_id = start_break_at("2026-12-08 #{start}")
        end_break_at("2026-12-08 #{finish}", **body)
        expect(response).to have_http_status(:ok), response.body
        expect(break_row(break_id).paid).to be(paid), "#{start}-#{finish} #{body}"
        expect(break_row(break_id).qualifying_unpaid_meal).to be(!paid)
      end
      expect(reviews).to be_empty
    end

    it "refuses an unanswered meal of 30:00 or more with meal_relief_required and writes nothing" do
      clock_in_at("2026-12-08 07:00")
      break_id = start_break_at("2026-12-08 08:00")
      before = in_company { TimekeepingClockAction.count }
      end_break_at("2026-12-08 08:30:00", action_key: "meal-unanswered")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("meal_relief_required")
      expect(response.parsed_body.dig("active_break", "id")).to eq(break_id)
      expect(break_row(break_id).status).to eq("active")
      in_company do
        expect(TimekeepingClockAction.count).to eq(before)
        expect(TimekeepingClockAction.where(action_key: "meal-unanswered")).to be_empty
      end
      # The answer goes out with a fresh key.
      end_break_at("2026-12-08 08:31", action_key: "meal-answered", fully_relieved: true)
      expect(response).to have_http_status(:ok)
      expect(break_row(break_id).qualifying_unpaid_meal).to be(true)
    end
  end

  describe "Go home (clock_out: true)" do
    it "saves the break end, the clock-out, both ClockActions and the punch at one timestamp, and replays both" do
      shift_id = clock_in_at("2026-12-08 08:00")
      break_id = start_break_at("2026-12-08 12:00", "paid_rest")
      key = "k" * 128
      end_break_at("2026-12-08 12:10", action_key: key, clock_out: true)
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body).to include("action" => "break_end_clock_out", "status" => "completed")
      expect(body.dig("punch", "punch_type")).to eq("clock_out")

      ended_at = guam.parse("2026-12-08 12:10")
      in_company do
        brk = TimekeepingBreak.find(break_id)
        shift = TimekeepingShift.find(shift_id)
        expect(brk.ended_at).to eq(ended_at)
        expect(shift).to have_attributes(status: "completed", clocked_out_at: ended_at, worked_seconds: 4 * 3600 + 600)
        parent = TimekeepingClockAction.find_by!(company_id: company.id, action_key: key)
        child_key = "internal/kiosk/clock_out/#{Digest::SHA256.hexdigest("#{key}/clock_out")}"
        expect(child_key.length).to eq(89)
        child = TimekeepingClockAction.find_by!(company_id: company.id, action_key: child_key)
        expect(parent.action_type).to eq("break_end")
        expect(child).to have_attributes(action_type: "clock_out", shift_id: shift.id)
        expect(child.request_fingerprint).to match(/\A\h{64}\z/)
        expect(child.request_fingerprint).not_to eq(parent.request_fingerprint)
        expect(child.punch).to have_attributes(occurred_at: ended_at, client_action_key: child_key, capture_channel: "kiosk")
      end

      counts = in_company { [ TimekeepingClockAction.count, TimekeepingPunch.count ] }
      at("2026-12-08 12:11") do
        token = sign_in!
        kiosk_post("breaks/end", { action_key: key, clock_out: true }, token: token)
      end
      expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      expect(response.parsed_body).to eq(body)
      expect(in_company { [ TimekeepingClockAction.count, TimekeepingPunch.count ] }).to eq(counts)
    end

    # Production, Dec 10: a deadlock answered 500 and the tablet told the
    # worker it didn't know whether Back to work saved. The first attempt
    # here deadlocks after its writes, inside the punch transaction.
    it "runs a deadlocked save once more and saves it once, and answers a second deadlock with the error" do
      shift_id = clock_in_at("2026-12-08 08:00")
      break_id = start_break_at("2026-12-08 12:00", "paid_rest")
      kiosk = Timekeeping::Kiosk.new
      allow(Timekeeping::Kiosk).to receive(:new).and_return(kiosk)
      deadlocks = 1
      allow(kiosk).to receive(:finalize_delivery!).and_wrap_original do |original, *args|
        if deadlocks.positive?
          deadlocks -= 1
          raise ActiveRecord::Deadlocked, "PG::TRDeadlockDetected: ERROR:  deadlock detected"
        end
        original.call(*args)
      end

      counts = in_company { [ TimekeepingClockAction.count, TimekeepingPunch.count ] }
      allow(Rails.logger).to receive(:warn).and_call_original
      end_break_at("2026-12-08 12:10", action_key: "go-home-retried", clock_out: true)
      expect(response).to have_http_status(:ok), response.body
      expect(Rails.logger).to have_received(:warn).with(/\[kiosk\] retrying after deadlock action=end_break/).once
      expect(response.headers["X-Idempotent-Replay"]).to be_nil
      expect(kiosk).to have_received(:finalize_delivery!).twice
      in_company do
        expect([ TimekeepingClockAction.count, TimekeepingPunch.count ]).to eq([ counts[0] + 2, counts[1] + 1 ])
        expect(TimekeepingBreak.find(break_id).ended_at).to eq(guam.parse("2026-12-08 12:10"))
        expect(TimekeepingShift.find(shift_id).status).to eq("completed")
      end

      clock_in_at("2026-12-08 12:30")
      break_id = start_break_at("2026-12-08 13:00", "paid_rest")
      deadlocks = 2
      expect do
        end_break_at("2026-12-08 13:10", action_key: "go-home-deadlocked", clock_out: true)
      end.to raise_error(ActiveRecord::Deadlocked)
      expect(deadlocks).to eq(0)
      in_company { expect(TimekeepingBreak.find(break_id).status).to eq("active") }
    end

    it "checks every clock-out refusal before writing: the break stays active and only the stored rejection saves" do
      earlier_id = clock_in_at("2026-12-07 08:00")
      at("2026-12-07 09:00") { expect(kiosk_post("clock/out", { action_key: "earlier-out" })).to have_http_status(:ok) }
      shift_id = clock_in_at("2026-12-08 08:00")
      break_id = start_break_at("2026-12-08 12:00", "paid_rest")
      # Stands in for an earlier shift whose corrected end runs into this one.
      allow(TimekeepingShift).to receive(:overlapping_raw_or_effective_interval)
        .and_return(TimekeepingShift.unscoped.where(id: earlier_id))
      end_break_at("2026-12-08 12:10", action_key: "go-home-overlap", clock_out: true)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["code"]).to eq("overlapping_shift")
      expect(response.parsed_body.dig("conflicting_shift", "id")).to eq(earlier_id)
      expect(break_row(break_id).status).to eq("active")
      in_company do
        expect(TimekeepingShift.find(shift_id).status).to eq("on_break")
        action = TimekeepingClockAction.find_by!(action_key: "go-home-overlap")
        expect(action).to have_attributes(outcome_kind: "rejected", action_type: "break_end", shift_id: nil)
        expect(TimekeepingPunch.where(shift_id: shift_id, punch_type: "clock_out")).to be_empty
        expect(TimekeepingShiftException.count).to eq(0)
      end
    end

    it "maps the break constraints to 409s instead of a 500" do
      service = Timekeeping::Kiosk.new
      { "idx_timekeeping_breaks_one_active_per_shift" => "overlapping_break",
        "timekeeping_breaks_no_overlapping_intervals" => "overlapping_break",
        "idx_timekeeping_breaks_scoped_start_key" => "clock_action_key_reused",
        "idx_timekeeping_breaks_scoped_end_key" => "clock_action_key_reused",
        "idx_timekeeping_shift_exceptions_scoped_key" => "clock_action_key_reused",
        "idx_timekeeping_shift_exceptions_long_break_unique" => "clock_action_key_reused",
        "idx_timekeeping_shift_exceptions_stale_review_unique" => "clock_action_key_reused" }.each do |index, code|
        error = ActiveRecord::RecordNotUnique.new(%(duplicate key value violates unique constraint "#{index}"))
        expect { service.send(:handle_unique_or_exclusion_error!, error) }
          .to raise_error(Timekeeping::Kiosk::ConflictError) { |raised| expect(raised.code).to eq(code) }
      end
    end

    it "maps a second break start that wins the race to the database to 409 overlapping_break" do
      clock_in_at("2026-12-08 08:00")
      start_break_at("2026-12-08 10:00", "paid_rest")
      allow_any_instance_of(TimekeepingShift).to receive(:on_break?).and_return(false)
      allow(TimekeepingBreak).to receive(:overlapping_interval).and_return(TimekeepingBreak.none)
      at("2026-12-08 10:01") { kiosk_post("breaks/start", { action_key: "race-start", break_type: "paid_rest" }) }
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("overlapping_break")
      in_company { expect(TimekeepingBreak.count).to eq(1) }
    end
  end

  describe "the long-break pay rule" do
    [
      [ "still on break", { break_check: "still_on_break", fully_relieved: true }, "still_on_break", true ],
      [ "forgot to end it", { break_check: "forgot_break_end" }, "forgot_break_end", nil ],
      [ "no answer (an old client, or a crossing)", { fully_relieved: true }, "none", true ]
    ].each do |label, body, answer, said_relieved|
      [ false, true ].each do |clock_out|
        it "saves a 4 h 35 min meal paid with one review: #{label}#{' with clock_out' if clock_out}" do
          clock_in_at("2026-12-08 07:00")
          break_id = start_break_at("2026-12-08 11:00")
          request = body.merge(action_key: "long-#{answer}")
          request[:clock_out] = true if clock_out
          end_break_at("2026-12-08 15:35", **request)
          expect(response).to have_http_status(:ok), response.body
          brk = break_row(break_id)
          expect(brk).to have_attributes(paid: true, fully_relieved: nil, qualifying_unpaid_meal: false, duration_seconds: 16_500)
          review = reviews("long_break_review").sole
          expect(review).to have_attributes(capture_channel: "kiosk", actor_user_id: nil, kiosk_device_id: @device[:id].to_i,
            authority_kind: "worker_report", employee_id: employee.id,
            client_action_key: "internal/kiosk/long_break_review/#{Digest::SHA256.hexdigest("long-#{answer}/long_break_review")}")
          expect(review.client_action_key.length).to eq(97)
          expect(review.metadata).to include("break_id" => break_id, "open_seconds" => 16_500, "threshold_seconds" => 5400,
            "worker_answer" => answer, "worker_said_relieved" => said_relieved)
          expect(response.parsed_body["review_exceptions"]).to eq([ { "id" => review.id.to_s, "exception_type" => "long_break_review" } ])
          expect_long_break_invariant!
        end
      end
    end

    it "pays a 31-minute rest break with a review, and keeps an 89-minute relieved meal unpaid with none" do
      clock_in_at("2026-12-08 07:00")
      rest_id = start_break_at("2026-12-08 08:00", "paid_rest")
      end_break_at("2026-12-08 08:31")
      meal_id = start_break_at("2026-12-08 10:00")
      end_break_at("2026-12-08 11:29", fully_relieved: true)
      expect(break_row(rest_id).paid).to be(true)
      expect(break_row(meal_id)).to have_attributes(paid: false, qualifying_unpaid_meal: true)
      expect(reviews("long_break_review").map { |row| row.metadata["break_id"] }).to eq([ rest_id ])
      expect_long_break_invariant!
    end

    it "compares unrounded: a meal of exactly 90:00.0 isn't long and one of 90:00.4 is" do
      expect(Timekeeping::LongBreakRule.long?(break_type: "unpaid_meal", started_at: guam.parse("2026-12-08 10:00"),
        ended_at: guam.parse("2026-12-08 11:30"), policy: Timekeeping::PolicySettings.default)).to be(false)
      expect(Timekeeping::LongBreakRule.long?(break_type: "unpaid_meal", started_at: guam.parse("2026-12-08 10:00"),
        ended_at: guam.parse("2026-12-08 11:30") + 0.4, policy: Timekeeping::PolicySettings.default)).to be(true)

      clock_in_at("2026-12-08 07:00")
      exact_id = start_break_at("2026-12-08 08:00")
      end_break_at("2026-12-08 09:30:00", fully_relieved: true)
      over_id = start_break_at("2026-12-08 10:00")
      end_break_at("2026-12-08 11:30:00", usec: 400_000, fully_relieved: true)
      expect(break_row(exact_id)).to have_attributes(paid: false, qualifying_unpaid_meal: true)
      expect(break_row(over_id)).to have_attributes(paid: true, fully_relieved: nil, duration_seconds: 5400)
      expect(reviews("long_break_review").map { |row| row.metadata["break_id"] }).to eq([ over_id ])
      expect_long_break_invariant!
    end

    it "gives each of two long breaks on one shift its own review" do
      clock_in_at("2026-12-08 06:00")
      first = start_break_at("2026-12-08 07:00", "paid_rest")
      end_break_at("2026-12-08 07:45")
      second = start_break_at("2026-12-08 08:00", "paid_rest")
      end_break_at("2026-12-08 08:40")
      expect(reviews("long_break_review").map { |row| row.metadata["break_id"] }).to eq([ first, second ])
      expect_long_break_invariant!
    end

    context "on the phone" do
      let(:worker) do
        create(:user, role: :portal_employee, organization: organization, company: company, name: "Luis Reyes",
          email: "luis.breaks@demo-clock.example", clerk_id: "user_kiosk_breaks_phone")
      end
      let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }
      # Built per request: the bearer token expires across travel_to.
      def phone
        bearer(worker.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json")
      end

      def phone_post(path, body)
        post "/api/v1/employee/clock/#{path}", params: body.to_json, headers: phone
        response
      end

      it "pays a 4-hour meal ended fully relieved by end_break, with a phone review and the worker as actor" do
        at("2026-12-08 07:00") { expect(phone_post("in", { action_key: "p-in" })).to have_http_status(:created) }
        at("2026-12-08 11:00") { phone_post("breaks/start", { action_key: "p-meal", break_type: "unpaid_meal" }) }
        expect(response).to have_http_status(:created), "#{response.status} #{response.body}"
        break_id = response.parsed_body.dig("break", "id")
        at("2026-12-08 15:00") { phone_post("breaks/end", { action_key: "p-meal-end", fully_relieved: true }) }
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("break", "paid")).to be(true)
        review = reviews("long_break_review").sole
        expect(response.parsed_body["review_exceptions"]).to eq([ { "id" => review.id.to_s, "exception_type" => "long_break_review" } ])
        expect(review).to have_attributes(capture_channel: "phone", actor_user_id: worker.id, employee_account_link_id: link.id)
        expect(review.metadata).to include("break_id" => break_id, "worker_answer" => "none", "worker_said_relieved" => true)
        expect(break_row(break_id)).to have_attributes(end_capture_channel: "phone", fully_relieved: nil)
        serialized = response.parsed_body.dig("shift", "exceptions").find { |row| row["exception_type"] == "long_break_review" }
        expect(serialized).to include("authorization_status" => "not_applicable", "effective_eligible" => false,
          "actor_name" => "Luis Reyes", "actor_label" => "Luis Reyes")
        expect_long_break_invariant!
      end

      it "ends a kiosk-started break normally when the phone sends Undo within the window, never voiding it" do
        clock_in_at("2026-12-08 07:00")
        break_id = start_break_at("2026-12-08 11:00", "unpaid_meal", key: "k-meal")
        at("2026-12-08 11:00:05") do
          phone_post("breaks/end", { action_key: "p-undo", break_id: break_id, undo: true, fully_relieved: true })
        end
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).not_to have_key("undone")
        expect(response.parsed_body.dig("break", "status")).to eq("completed")
        expect(break_row(break_id)).to have_attributes(status: "completed", capture_channel: "kiosk", end_capture_channel: "phone",
          undone_at: nil, undone_action_key: nil, end_action_key: "p-undo")
      end

      it "uses the company's meal limit on the phone too" do
        in_company { BreakPolicyHelpers.policy_settings!(company, long_meal_threshold_minutes: 180) }
        at("2026-12-08 07:00") { phone_post("in", { action_key: "c-in" }) }
        at("2026-12-08 11:00") { phone_post("breaks/start", { action_key: "c-meal", break_type: "unpaid_meal" }) }
        break_id = response.parsed_body.dig("break", "id")
        at("2026-12-08 13:30") { phone_post("breaks/end", { action_key: "c-meal-end", fully_relieved: true }) }
        expect(response).to have_http_status(:ok), response.body
        expect(break_row(break_id)).to have_attributes(paid: false, qualifying_unpaid_meal: true)
        expect(reviews("long_break_review")).to be_empty
      end

      it "applies the rule when recovering a missed clock-out ends a break 3 hours after it started" do
        at("2026-12-08 07:00") { phone_post("in", { action_key: "m-in" }) }
        shift_id = response.parsed_body.dig("shift", "id")
        at("2026-12-08 11:00") { phone_post("breaks/start", { action_key: "m-meal", break_type: "unpaid_meal" }) }
        break_id = response.parsed_body.dig("break", "id")
        at("2026-12-08 18:00") do
          phone_post("recoveries", {
            action_key: "m-recover", recovery_kind: "missed_clock_out", recovery_source: "missed_punch",
            reason: "Forgot to end my lunch and clock out", shift_id: shift_id,
            clocked_out_at: "2026-12-08T17:00:00+10:00", active_break_id: break_id,
            active_break_ended_at: "2026-12-08T14:00:00+10:00", active_break_fully_relieved: true
          })
        end
        expect(response).to have_http_status(:ok), response.body
        expect(break_row(break_id)).to have_attributes(paid: true, fully_relieved: nil, end_capture_channel: "manual_recovery")
        review = reviews("long_break_review").sole
        expect(review).to have_attributes(capture_channel: "manual_recovery", actor_user_id: worker.id)
        expect(review.metadata).to include("break_id" => break_id, "open_seconds" => 3 * 3600)
        expect(response.parsed_body["review_exceptions"].size).to eq(1)
        expect_long_break_invariant!
      end

      it "applies the rule per listed break in an outage recovery and validates totals with the paid result" do
        at("2026-12-09 10:00") do
          phone_post("recoveries", {
            action_key: "o-recover", recovery_kind: "outage_shift", recovery_source: "outage",
            reason: "Network outage", clocked_in_at: "2026-12-08T07:00:00+10:00", clocked_out_at: "2026-12-08T17:00:00+10:00",
            breaks: [
              { break_type: "unpaid_meal", started_at: "2026-12-08T11:00:00+10:00", ended_at: "2026-12-08T15:35:00+10:00",
                fully_relieved: true }
            ]
          })
        end
        expect(response).to have_http_status(:created), response.body
        shift = response.parsed_body["shift"]
        expect(shift).to include("worked_seconds" => 10 * 3600, "paid_break_seconds" => 16_500, "unpaid_break_seconds" => 0)
        brk = in_company { TimekeepingBreak.sole }
        expect(brk).to have_attributes(paid: true, fully_relieved: nil, end_capture_channel: "manual_recovery")
        review = reviews("long_break_review").sole
        expect(review).to have_attributes(capture_channel: "manual_recovery", actor_user_id: worker.id,
          client_action_key: "internal/mr/lbr0/#{Digest::SHA256.hexdigest('o-recover/lbr0')}")
        expect(review.metadata["break_id"]).to eq(brk.id.to_s)
        expect_long_break_invariant!
      end
    end
  end

  # p1.08 B5: the limits are the company's policy, and each review keeps the
  # threshold it used, so a later change never rewrites history.
  describe "the company's long-break limits" do
    def set_policy!(**attributes)
      in_company { BreakPolicyHelpers.policy_settings!(company, **attributes) }
    end

    it "uses a 60-minute meal and 20-minute rest limit, records them, and keeps the break paid until reviewed" do
      set_policy!(long_meal_threshold_minutes: 60, long_rest_threshold_minutes: 20)
      clock_in_at("2026-12-08 07:00")
      rest_id = start_break_at("2026-12-08 08:00", "paid_rest")
      end_break_at("2026-12-08 08:21")
      meal_id = start_break_at("2026-12-08 10:00")
      end_break_at("2026-12-08 11:01", fully_relieved: true)
      expect(response).to have_http_status(:ok), response.body

      expect(break_row(rest_id).paid).to be(true)
      expect(break_row(meal_id)).to have_attributes(paid: true, fully_relieved: nil, qualifying_unpaid_meal: false)
      rows = reviews("long_break_review").sort_by(&:id)
      expect(rows.map { |row| row.metadata.values_at("break_id", "threshold_seconds", "pay_policy") }).to eq([
        [ rest_id, 20 * 60, "paid_until_reviewed" ],
        [ meal_id, 60 * 60, "paid_until_reviewed" ]
      ])
      expect(rows.last.evidence_summary).to include("limit 1 h 0 min")
    end

    it "leaves a 100-minute relieved meal unpaid under a 120-minute limit, and shows the limit in the open check" do
      set_policy!(long_meal_threshold_minutes: 120)
      clock_in_at("2026-12-08 07:00")
      meal_id = start_break_at("2026-12-08 10:00")
      end_break_at("2026-12-08 11:40", fully_relieved: true)
      expect(response).to have_http_status(:ok), response.body
      expect(break_row(meal_id)).to have_attributes(paid: false, qualifying_unpaid_meal: true)
      expect(reviews("long_break_review")).to be_empty

      brk = in_company { TimekeepingBreak.find(meal_id) }
      policy = in_company { Timekeeping::PolicySettings.for(company) }
      expect(Timekeeping::LongBreakRule.open_check(brk, at: brk.started_at + 121.minutes, policy: policy))
        .to eq("state" => "long", "open_seconds" => 121 * 60, "threshold_seconds" => 120 * 60)
      expect(Timekeeping::LongBreakRule.open_check(brk, at: brk.started_at + 120.minutes, policy: policy)).to eq("state" => "ok")
    end
  end

  describe "No, I forgot to clock out, on a break" do
    it "ends a 6-minute rest and the shift in one save with one stale_shift_review, never shift_on_break" do
      shift_id = clock_in_at("2026-12-08 06:00")
      # The shift is already stale; "Yes, still working" comes before the break.
      break_id = start_break_at("2026-12-08 21:00", "paid_rest", shift_check: "still_working")
      end_break_at("2026-12-08 21:06", action_key: "forgot-out", clock_out: true, shift_check: "forgot_clock_out")
      expect(response).to have_http_status(:ok), response.body
      expect(break_row(break_id).status).to eq("completed")
      in_company { expect(TimekeepingShift.find(shift_id).status).to eq("completed") }
      review = reviews("stale_shift_review").sole
      expect(review).to have_attributes(capture_channel: "kiosk", kiosk_session_id: be_present, actor_user_id: nil)
      expect(review.metadata).to include("action_kind" => "break_end_clock_out", "break_id" => break_id,
        "worker_answer" => "forgot_clock_out")
      expect(reviews("long_break_review")).to be_empty
    end

    it "saves a 35-minute meal paid without asking" do
      clock_in_at("2026-12-08 06:00")
      break_id = start_break_at("2026-12-08 12:00")
      end_break_at("2026-12-08 12:35", clock_out: true, shift_check: "forgot_clock_out")
      expect(response).to have_http_status(:ok), response.body
      expect(break_row(break_id)).to have_attributes(paid: true, fully_relieved: nil)
    end

    it "refuses forgot_clock_out without clock_out" do
      clock_in_at("2026-12-08 06:00")
      break_id = start_break_at("2026-12-08 12:00", "paid_rest")
      end_break_at("2026-12-08 12:05", shift_check: "forgot_clock_out")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_shift_check")
      expect(break_row(break_id).status).to eq("active")
    end
  end

  describe "database constraints" do
    let(:worker) do
      create(:user, role: :portal_employee, organization: organization, company: company, name: "Luis Reyes",
        email: "luis.breaks@demo-clock.example", clerk_id: "user_kiosk_breaks_constraints")
    end
    let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }

    before do
      @shift_id = clock_in_at("2026-12-08 07:00")
      @session_id = @session.dig("worker") && in_company { TimekeepingKioskSession.order(:id).last.id }
    end

    def shift
      in_company { TimekeepingShift.find(@shift_id) }
    end

    def refused(name, table_class, attributes)
      expect do
        in_company { ApplicationRecord.transaction(requires_new: true) { table_class.insert!(attributes) } }
      end.to raise_error(ActiveRecord::StatementInvalid, /#{name}/)
    end

    def accepted(table_class, attributes)
      in_company { table_class.insert!(attributes) }
    end

    def exception_row(overrides = {})
      row = shift
      {
        company_id: company.id, clock_subject_id: row.clock_subject_id, employee_id: employee.id, shift_id: row.id,
        module_switch_id: row.module_switch_id, exception_type: "long_break_review", authority_kind: "worker_report",
        capture_channel: "kiosk", recorded_at: Time.current, work_date: row.clock_in_work_date,
        workweek_started_on: row.workweek_started_on, timezone: "Pacific/Guam", reason: "Review", evidence_summary: "Evidence",
        client_action_key: "spec-#{SecureRandom.hex(6)}", metadata: { "break_id" => "1" },
        kiosk_device_id: @device[:id].to_i, kiosk_session_id: @session_id, actor_user_id: nil, created_at: Time.current
      }.merge(overrides)
    end

    def phone_ids
      { capture_channel: "phone", actor_user_id: worker.id, employee_account_link_id: link.id, kiosk_device_id: nil, kiosk_session_id: nil }
    end

    def break_row_attributes(overrides = {})
      row = shift
      {
        company_id: company.id, clock_subject_id: row.clock_subject_id, employee_id: employee.id, shift_id: row.id,
        module_switch_id: row.module_switch_id, break_type: "paid_rest", capture_channel: "kiosk", status: "completed",
        started_at: guam.parse("2026-12-08 08:00"), ended_at: guam.parse("2026-12-08 08:10"),
        start_work_date: row.clock_in_work_date, end_work_date: row.clock_in_work_date,
        workweek_started_on: row.workweek_started_on, timezone: "Pacific/Guam", duration_seconds: 600, paid: true,
        qualifying_unpaid_meal: false, start_action_key: "spec-bs-#{SecureRandom.hex(6)}",
        end_action_key: "spec-be-#{SecureRandom.hex(6)}", kiosk_device_id: @device[:id].to_i, kiosk_session_id: @session_id,
        actor_user_id: nil, metadata: {}, created_at: Time.current, updated_at: Time.current
      }.merge(overrides)
    end

    it "accepts each review type and refuses rows that break the review rules" do
      accepted(TimekeepingShiftException, exception_row)
      accepted(TimekeepingShiftException, exception_row(exception_type: "stale_shift_review",
        metadata: { "action_kind" => "clock_out" }))
      accepted(TimekeepingShiftException, exception_row(exception_type: "late_delivery_review",
        metadata: { "action_kind" => "break_end", "break_id" => "7" }))
      accepted(TimekeepingShiftException, exception_row(metadata: { "break_id" => "2" }, **phone_ids))

      # Kiosk rows: device and session ids, no actor or link, review types only.
      refused("timekeeping_shift_exceptions_kiosk_check", TimekeepingShiftException,
        exception_row(kiosk_device_id: nil, kiosk_session_id: nil, metadata: { "break_id" => "3" }))
      refused("timekeeping_shift_exceptions_kiosk_check", TimekeepingShiftException,
        exception_row(actor_user_id: worker.id, metadata: { "break_id" => "3" }))
      refused("timekeeping_shift_exceptions_kiosk_check", TimekeepingShiftException,
        exception_row(employee_account_link_id: link.id, actor_user_id: worker.id, metadata: { "break_id" => "3" }))
      refused("timekeeping_shift_exceptions_kiosk_check", TimekeepingShiftException,
        exception_row(exception_type: "meal_waiver", worker_consented: true, metadata: {}))
      # Other channels: no kiosk ids, and an actor.
      refused("timekeeping_shift_exceptions_non_kiosk_ids_check", TimekeepingShiftException,
        exception_row(**phone_ids, kiosk_device_id: @device[:id].to_i, metadata: { "break_id" => "4" }))
      refused("timekeeping_shift_exceptions_non_kiosk_ids_check", TimekeepingShiftException,
        exception_row(capture_channel: "manual_recovery", actor_user_id: worker.id, kiosk_session_id: @session_id,
          kiosk_device_id: nil, metadata: { "break_id" => "4" }))
      refused("timekeeping_shift_exceptions_actor_check", TimekeepingShiftException,
        exception_row(**phone_ids, actor_user_id: nil, employee_account_link_id: nil, metadata: { "break_id" => "4" }))
      # Metadata names the break and the action.
      refused("timekeeping_shift_exceptions_long_break_check", TimekeepingShiftException, exception_row(metadata: { "break_id" => "x1" }))
      # A CHECK passes on NULL, so a missing key is refused too.
      refused("timekeeping_shift_exceptions_long_break_check", TimekeepingShiftException, exception_row(metadata: {}))
      refused("timekeeping_shift_exceptions_review_action_check", TimekeepingShiftException,
        exception_row(exception_type: "stale_shift_review", metadata: {}))
      refused("timekeeping_shift_exceptions_review_action_check", TimekeepingShiftException,
        exception_row(exception_type: "late_delivery_review", metadata: { "action_kind" => "break_start" }))
      refused("timekeeping_shift_exceptions_kiosk_types_check", TimekeepingShiftException,
        exception_row(exception_type: "stale_shift_review", metadata: { "action_kind" => "clock_out" }, **phone_ids))
      # Never a consent or an emergency.
      { worker_consented: true, employer_consented: true, extraordinary_emergency: true, related_shift_id: @shift_id }.each do |field, value|
        refused("timekeeping_shift_exceptions_(review|split|worker_report|meal)", TimekeepingShiftException,
          exception_row(field => value, metadata: { "break_id" => "5" }))
      end
    end

    it "allows one stale review per break action and replays a second write of the same one" do
      first = accepted(TimekeepingShiftException, exception_row(exception_type: "stale_shift_review",
        metadata: { "action_kind" => "break_start", "break_id" => "11" }))
      accepted(TimekeepingShiftException, exception_row(exception_type: "stale_shift_review",
        metadata: { "action_kind" => "break_start", "break_id" => "12" }))
      accepted(TimekeepingShiftException, exception_row(exception_type: "late_delivery_review",
        metadata: { "action_kind" => "break_end", "break_id" => "11" }))
      accepted(TimekeepingShiftException, exception_row(exception_type: "late_delivery_review",
        metadata: { "action_kind" => "break_end", "break_id" => "12" }))
      expect(first).to be_present

      attributes = exception_row(exception_type: "stale_shift_review", metadata: { "action_kind" => "break_start", "break_id" => "11" })
      replayed = in_company do
        session = TimekeepingKioskSession.find(@session_id)
        Timekeeping::ReviewExceptions.record!(**attributes.except(:kiosk_device_id, :kiosk_session_id, :created_at),
          kiosk_device: session.kiosk_device, kiosk_session: session)
      end
      expect(replayed.metadata).to include("break_id" => "11", "action_kind" => "break_start")
      expect(reviews("stale_shift_review").size).to eq(2)
    end

    it "keeps meal-waiver uniqueness through the v2 index" do
      waiver = exception_row(exception_type: "meal_waiver", worker_consented: true, metadata: {}, **phone_ids)
      accepted(TimekeepingShiftException, waiver)
      refused("idx_timekeeping_shift_exceptions_meal_waiver_v2_unique", TimekeepingShiftException,
        waiver.merge(client_action_key: "spec-waiver-2"))
    end

    it "refuses kiosk breaks without ids, phone or manual breaks with them, and a phone break without an actor" do
      accepted(TimekeepingBreak, break_row_attributes)
      refused("timekeeping_breaks_kiosk_check", TimekeepingBreak, break_row_attributes(kiosk_session_id: nil))
      refused("timekeeping_breaks_phone_link_check", TimekeepingBreak, break_row_attributes(
        capture_channel: "phone", actor_user_id: worker.id, employee_account_link_id: link.id, kiosk_session_id: nil,
        started_at: guam.parse("2026-12-08 09:00"), ended_at: guam.parse("2026-12-08 09:10")))
      refused("timekeeping_breaks_manual_no_kiosk_check", TimekeepingBreak, break_row_attributes(
        capture_channel: "manual_recovery", actor_user_id: worker.id, kiosk_device_id: nil,
        started_at: guam.parse("2026-12-08 09:00"), ended_at: guam.parse("2026-12-08 09:10")))
      refused("timekeeping_breaks_actor_check", TimekeepingBreak, break_row_attributes(
        capture_channel: "manual_recovery", kiosk_device_id: nil, kiosk_session_id: nil,
        started_at: guam.parse("2026-12-08 09:00"), ended_at: guam.parse("2026-12-08 09:10")))
      refused("timekeeping_breaks_end_channel_check", TimekeepingBreak, break_row_attributes(end_capture_channel: "fax",
        started_at: guam.parse("2026-12-08 09:00"), ended_at: guam.parse("2026-12-08 09:10")))
    end

    it "freezes a break's kiosk ids and sets its end channel once, when it ends" do
      break_id = start_break_at("2026-12-08 10:00", "paid_rest")
      other_session = at("2026-12-08 10:01") { sign_in! && in_company { TimekeepingKioskSession.order(:id).last.id } }
      in_company do
        brk = TimekeepingBreak.find(break_id)
        expect do
          ApplicationRecord.transaction(requires_new: true) { brk.update_columns(kiosk_session_id: other_session) }
        end.to raise_error(ActiveRecord::StatementInvalid, /start facts, notes, and metadata are immutable/)
        expect do
          ApplicationRecord.transaction(requires_new: true) { brk.update_columns(end_capture_channel: "kiosk") }
        end.to raise_error(ActiveRecord::StatementInvalid, /end capture channel can only be set once/)
      end
      end_break_at("2026-12-08 10:10")
      expect(break_row(break_id).end_capture_channel).to eq("kiosk")
    end
  end

  # Dec 19 QA (P2): Today / This week on the kiosk must leave out meals already
  # ended on the open shift, by the same rule clock-out uses for paid time.
  describe "active shift ended_unpaid_break_seconds" do
    def active_shift_payload
      @session.dig("worker", "active_shift")
    end

    it "is 0 with no breaks and while a meal is still running" do
      clock_in_at("2026-12-08 07:00")
      at("2026-12-08 07:30") { sign_in! }
      expect(active_shift_payload).to include("ended_unpaid_break_seconds" => 0)

      start_break_at("2026-12-08 08:00")
      at("2026-12-08 08:15") { sign_in! }
      expect(@session.dig("worker", "status")).to eq("on_break")
      expect(active_shift_payload).to include("ended_unpaid_break_seconds" => 0)
    end

    it "counts an ended 31-minute unpaid meal and matches the clock-out paid time" do
      shift_id = clock_in_at("2026-12-08 07:00")
      break_id = start_break_at("2026-12-08 08:00")
      expect(end_break_at("2026-12-08 08:31", shift_id: shift_id, break_id: break_id, fully_relieved: true)).to have_http_status(:ok)
      expect(response.parsed_body.dig("break", "paid")).to be(false)

      at("2026-12-08 08:40") { sign_in! }
      expect(@session.dig("worker", "status")).to eq("working")
      expect(active_shift_payload).to include("ended_unpaid_break_seconds" => 31 * 60)
      elapsed = (guam.parse("2026-12-08 08:40") - guam.parse("2026-12-08 07:00")).to_i

      at("2026-12-08 08:40") { expect(kiosk_post("clock/out", { action_key: "out-wt2b", shift_id: shift_id })).to have_http_status(:ok) }
      expect(response.parsed_body.dig("shift", "worked_seconds")).to eq(elapsed - (31 * 60))
    end

    it "keeps the ended meal on a refusal's active_shift (worker_state_details)" do
      shift_id = clock_in_at("2026-12-08 07:00")
      meal = start_break_at("2026-12-08 08:00")
      expect(end_break_at("2026-12-08 08:31", shift_id: shift_id, break_id: meal, fully_relieved: true)).to have_http_status(:ok)

      at("2026-12-08 08:40") do
        expect(kiosk_post("breaks/end", { action_key: "not-on-break-wt2b" })).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "not_on_break", "worker_status" => "working")
        expect(response.parsed_body["active_shift"]).to include("id" => shift_id.to_s, "ended_unpaid_break_seconds" => 31 * 60)

        expect(kiosk_post("clock/in", { action_key: "again-in-wt2b" })).to have_http_status(:conflict)
        expect(response.parsed_body["active_shift"]).to include("ended_unpaid_break_seconds" => 31 * 60)
      end
    end

    it "counts only ended meals while a second break runs, and undo hands the total back" do
      shift_id = clock_in_at("2026-12-08 07:00")
      meal = start_break_at("2026-12-08 08:00")
      expect(end_break_at("2026-12-08 08:31", shift_id: shift_id, break_id: meal, fully_relieved: true)).to have_http_status(:ok)

      second = start_break_at("2026-12-08 09:00")
      at("2026-12-08 09:20") do
        sign_in!
        expect(@session.dig("worker", "status")).to eq("on_break")
        expect(@session.dig("worker", "active_break", "id")).to eq(second)
        expect(active_shift_payload).to include("ended_unpaid_break_seconds" => 31 * 60)
      end

      at("2026-12-08 09:20:30") do
        token = sign_in!
        expect(kiosk_post("breaks/end", { action_key: "end-second-wt2b", shift_id: shift_id, break_id: second, fully_relieved: true },
          token: token)).to have_http_status(:ok)
        expect(response.parsed_body.dig("break", "paid")).to be(false)
        travel 3.seconds
        post "/api/v1/kiosk/actions/end-second-wt2b/undo", params: {}.to_json, headers: {
          "CONTENT_TYPE" => "application/json",
          "X-Kiosk-Device-Token" => @device[:token],
          "X-Kiosk-Session-Token" => token
        }
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body).to include("undone" => true, "undone_action" => "break_end")
        expect(response.parsed_body.dig("worker", "status")).to eq("on_break")
        expect(response.parsed_body.dig("worker", "active_shift")).to include("ended_unpaid_break_seconds" => 31 * 60)
      end
    end

    it "leaves paid rest breaks and not-relieved meals in paid time, and takes out a short relieved lunch" do
      shift_id = clock_in_at("2026-12-08 07:00")
      rest = start_break_at("2026-12-08 08:00", "paid_rest")
      expect(end_break_at("2026-12-08 08:10", shift_id: shift_id, break_id: rest)).to have_http_status(:ok)
      short = start_break_at("2026-12-08 09:00")
      expect(end_break_at("2026-12-08 09:20", shift_id: shift_id, break_id: short, fully_relieved: true)).to have_http_status(:ok)
      expect(response.parsed_body.dig("break", "paid")).to be(false)
      interrupted = start_break_at("2026-12-08 10:00")
      expect(end_break_at("2026-12-08 10:35", shift_id: shift_id, break_id: interrupted, fully_relieved: false)).to have_http_status(:ok)
      expect(response.parsed_body.dig("break", "paid")).to be(true)

      at("2026-12-08 10:50") { sign_in! }
      expect(active_shift_payload).to include("ended_unpaid_break_seconds" => 20 * 60)
    end
  end

  describe "readers" do
    def kiosk_long_break!
      clock_in_at("2026-12-08 07:00")
      start_break_at("2026-12-08 08:00", "paid_rest")
      end_break_at("2026-12-08 08:40")
      reviews("long_break_review").sole
    end

    def reviewer!
      reviewer = create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin",
        clerk_id: "user_kiosk_breaks_reviewer")
      in_company do
        group = TimekeepingReviewGroup.create!(company: company, name: "Front desk", status: "active", created_by_user: admin)
        TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: reviewer, status: "active",
          assigned_by_user: admin, assigned_at: Time.current)
        Timekeeping::Assignments.new.assign_worker!(company: company, employee_id: employee.id,
          params: { site_ids: [ @site ], primary_site_id: @site, review_group_id: group.id }, authorize: auth)
      end
      reviewer
    end

    def reviewer_headers(reviewer)
      bearer(reviewer.clerk_id).merge("X-Company-Id" => company.id.to_s, "X-Organization-Id" => organization.id.to_s,
        "CONTENT_TYPE" => "application/json")
    end

    it "leaves a manager's correction of a long break to the manager: the rule writes nothing" do
      reviewer = reviewer!
      clock_in_at("2026-12-08 07:00")
      break_id = start_break_at("2026-12-08 11:00")
      end_break_at("2026-12-08 15:35", fully_relieved: true, clock_out: true)
      shift_id = break_row(break_id).shift_id
      at("2026-12-08 18:00") do
        get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: reviewer_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        token = response.parsed_body.dig("shift", "source_revision", "revision_token")
        expect(Timekeeping::LongBreakRule).not_to receive(:apply)
        post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections", headers: reviewer_headers(reviewer),
          params: {
            action_key: "correct-long-break", corrected_clocked_in_at: "2026-12-08T07:00:00+10:00",
            corrected_clocked_out_at: "2026-12-08T15:35:00+10:00", corrected_paid_break_seconds: 0,
            corrected_unpaid_break_seconds: 2700, reason: "Real lunch was 45 minutes; confirmed with Luis.",
            expected_correction_revision: 0, expected_decision_number: 0, expected_revision_token: token
          }.to_json
        expect(response).to have_http_status(:created), response.body
      end
      expect(break_row(break_id)).to have_attributes(paid: true, fully_relieved: nil)
      expect(reviews.map(&:exception_type)).to eq([ "long_break_review" ])
    end

    it "serializes kiosk reviews as Kiosk (Counter Tablet), not applicable and not eligible" do
      reviewer = reviewer!
      review = kiosk_long_break!
      phone_row = in_company do
        Timekeeping::PhoneClock.allocate.send(:serialize_exception, TimekeepingShiftException.includes(:kiosk_device).find(review.id),
          policy_summary: {}, all_exceptions: [], exceeding_pairs: [])
      end
      expect(phone_row).to include("exception_type" => "long_break_review", "actor_name" => "Kiosk (Counter Tablet)",
        "actor_label" => "Kiosk (Counter Tablet)", "authorization_status" => "not_applicable", "effective_eligible" => false)

      get "/api/v1/admin/timekeeping_reviews/shifts/#{review.shift_id}", headers: reviewer_headers(reviewer)
      expect(response).to have_http_status(:ok), response.body
      row = response.parsed_body.dig("shift", "exceptions").find { |exc| exc["exception_type"] == "long_break_review" }
      expect(row).to include("actor_user_id" => nil, "actor_name" => nil, "actor_label" => "Kiosk (Counter Tablet)",
        "capture_channel" => "kiosk")
    end

    it "labels 20 kiosk exceptions through ShiftReview with one device query" do
      reviewer = reviewer!
      review = kiosk_long_break!
      in_company do
        template = TimekeepingShiftException.sole
        19.times do |i|
          ReviewExceptionsSpecRows.copy!(template, "internal/kiosk/stale_shift_review/#{format('%064d', i)}", i)
        end
      end
      queries = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        queries << payload[:sql] if payload[:sql].include?("timekeeping_kiosk_devices")
      end
      get "/api/v1/admin/timekeeping_reviews/shifts/#{review.shift_id}", headers: reviewer_headers(reviewer)
      ActiveSupport::Notifications.unsubscribe(subscriber)
      expect(response).to have_http_status(:ok), response.body
      labels = response.parsed_body.dig("shift", "exceptions").map { |exc| exc.fetch("actor_label") }
      expect(labels.size).to eq(20)
      expect(labels.uniq).to eq([ "Kiosk (Counter Tablet)" ])
      # 1 preloaded device query for shift detail + 1 for the policy-window shift load (never N+1 across 20 exceptions).
      expect(queries.size).to be <= 2
    end

    it "does not let a client force a short meal paid via forgot_break_end" do
      clock_in_at("2026-12-08 07:00")
      break_id = start_break_at("2026-12-08 11:00")

      end_break_at("2026-12-08 11:45", break_check: "forgot_break_end", expect_status: :unprocessable_entity)
      expect(response.parsed_body.fetch("code")).to eq("meal_relief_required")
      expect(break_row(break_id)).to be_active

      end_break_at("2026-12-08 11:45", break_check: "forgot_break_end", fully_relieved: true)
      expect(break_row(break_id)).to have_attributes(paid: false, qualifying_unpaid_meal: true, fully_relieved: true)
      expect(reviews).to be_empty
    end

    it "refuses internal review exception types on phone exception endpoints" do
      %w[long_break_review stale_shift_review late_delivery_review].each do |type|
        expect do
          Timekeeping::PhoneClock.allocate.send(:normalize_exception_type!, type)
        end.to raise_error(Timekeeping::PhoneClock::ValidationError) { |err| expect(err.code).to eq("invalid_exception_type") }
      end
    end
  end
  describe "the no-question lunch default and the worked-lunch report (W-B1)" do
    before { BreakPolicyHelpers.policy_settings!(company, meal_relief_question: false) }

    def report_at(local, break_id, key: "kr-#{SecureRandom.hex(4)}")
      at(local) { kiosk_post("breaks/worked_lunch_reports", { action_key: key, break_id: break_id }) }
    end

    it "saves an unanswered lunch unpaid by company policy at any length, and offers the report" do
      shift_id = clock_in_at("2026-12-08 07:00")
      lunch = start_break_at("2026-12-08 11:00")
      expect(end_break_at("2026-12-08 11:40")).to have_http_status(:ok), response.body
      expect(response.parsed_body["break"]).to include("paid" => false, "meal_relief_source" => "company_policy")
      short = start_break_at("2026-12-08 13:00")
      expect(end_break_at("2026-12-08 13:20")).to have_http_status(:ok)
      expect(response.parsed_body["break"]).to include("paid" => false, "meal_relief_source" => "company_policy")

      at("2026-12-08 13:30") { sign_in! }
      worker = @session.fetch("worker")
      expect(worker).to include("meal_relief_question" => false)
      expect(worker["break_options"].map { |option| option["kind"] }).to eq(%w[paid_rest unpaid_meal])
      expect(worker["reportable_lunches"].map { |row| row["break_id"] }).to contain_exactly(lunch.to_s, short.to_s)
      expect(shift_id).to be_present
    end

    it "files an append-only report right after lunch or at the next PIN entry, and refuses an old lunch" do
      shift_id = clock_in_at("2026-12-08 07:00")
      lunch = start_break_at("2026-12-08 11:00")
      end_break_at("2026-12-08 11:40")
      before_break = in_company { TimekeepingBreak.find(lunch).attributes }

      expect(report_at("2026-12-08 11:41", lunch, key: "kiosk-worked")).to have_http_status(:created), response.body
      expect(response.parsed_body["lunch_report"]).to include("break_id" => lunch.to_s, "capture_channel" => "kiosk")
      expect(report_at("2026-12-08 11:42", lunch, key: "kiosk-worked")).to have_http_status(:ok)
      in_company do
        expect(TimekeepingBreak.find(lunch).attributes).to eq(before_break)
        expect(TimekeepingShiftReviewDecision.where(shift_id: shift_id)).to be_empty
        report = TimekeepingShiftException.find_by!(exception_type: "meal_interruption_report")
        expect(report).to have_attributes(capture_channel: "kiosk", authority_kind: "worker_report", actor_user_id: nil)
        expect(AuditLog.where(company_id: company.id, action: "timekeeping_shift#worked_during_lunch_reported").sole.user_id).to be_nil
      end

      at("2026-12-09 07:00") { expect(kiosk_post("clock/out", { action_key: "out-late" })).to have_http_status(:ok) }
      day_two = clock_in_at("2026-12-10 07:00")
      old_lunch = start_break_at("2026-12-10 11:00")
      end_break_at("2026-12-10 11:45")
      expect(report_at("2026-12-11 23:46", old_lunch).parsed_body["code"]).to eq("break_not_reportable_here")
      expect(response.parsed_body["error"] || response.parsed_body["message"]).to include("Ask your manager")
      expect(day_two).to be_present
    end

    it "refuses with 'ask your manager' once the lunch is in a locked period, and writes nothing" do
      clock_in_at("2026-12-08 07:00")
      lunch = start_break_at("2026-12-08 11:00")
      end_break_at("2026-12-08 11:40")
      allow(Timekeeping::PeriodLocks).to receive(:covering_lock).and_return(Object.new)
      expect(report_at("2026-12-08 11:41", lunch)).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("period_locked")
      expect(response.parsed_body["error"] || response.parsed_body["message"]).to include("Ask your manager")
      in_company { expect(TimekeepingShiftException.where(exception_type: "meal_interruption_report")).to be_empty }
    end
  end
end

# Builds extra kiosk review rows from a real one for the preload spec.
module ReviewExceptionsSpecRows
  module_function

  def copy!(template, key, index)
    attrs = template.attributes.except("id", "created_at")
    TimekeepingShiftException.create!(attrs.merge(
      "exception_type" => "stale_shift_review",
      "client_action_key" => key,
      "metadata" => { "action_kind" => "break_end", "break_id" => (index + 1000).to_s, "worker_answer" => "none" }
    ))
  end
end
