# frozen_string_literal: true

require "rails_helper"

# p1.08 B4b delivery (spec 4.15, 8.3, 8.4, 8.8, 8.10, 11.3 B4b, 12 #12 and
# #21): intents, the commit grant and its revocation, the recorded-time rule
# with the 2-minute late review, refusals that survive a 4xx, /cancel and
# /failed, the new session after a forgotten clock-out, the sweep,
# last_action_problem, the leaving report and the Didn't save admin API.
RSpec.describe "Kiosk delivery", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Kiosk Delivery Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-delivery-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-delivery-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_kiosk_delivery_admin") }
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Luis", last_name: "Reyes") }
  let(:auth) { ->(_locked) { admin } }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "luis.delivery@demo-clock.example"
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
      @site = Timekeeping::Assignments.new.create_site!(company: company, params: { name: "Tamuning Clinic", code: "TAM" },
        authorize: auth)[:id]
    end
    assign!(employee)
    @device = pair_kiosk!("Counter Tablet")
    @pin = assign_pin!(employee)
  end

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def assign!(target)
    in_company do
      Timekeeping::Assignments.new.assign_worker!(company: company, employee_id: target.id,
        params: { site_ids: [ @site ], primary_site_id: @site }, authorize: auth)
    end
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

  def sign_in!(pin: @pin, device: @device)
    post "/api/v1/kiosk/sessions", params: { pin: pin }.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device[:token] }
    expect(response).to have_http_status(:created), response.body
    @session = response.parsed_body
    @token = @session.fetch("session_token")
    @grant = @session.dig("commit_grant", "token")
    @session
  end

  def kiosk_post(path, body = {}, token: @token, grant: nil, attended: nil, device: @device, key: nil)
    headers = { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => device[:token] }
    headers["X-Kiosk-Session-Token"] = token if token
    headers["X-Kiosk-Commit-Grant"] = grant if grant
    headers["X-Kiosk-Attended"] = attended.to_s unless attended.nil?
    headers["Idempotency-Key"] = key if key
    post "/api/v1/kiosk/#{path}", params: body.to_json, headers: headers
    response
  end

  def intent!(key, kind = "clock_in", elapsed_ms: 0, token: @token)
    kiosk_post("actions/intent", { action_key: key, kind: kind, elapsed_ms: elapsed_ms }, token: token)
    expect(response).to have_http_status(:accepted), response.body
  end

  def intent_for(key)
    in_company { TimekeepingKioskActionIntent.find_by!(company_id: company.id, action_key: key) }
  end

  def session_row(id = nil)
    in_company { id ? TimekeepingKioskSession.find(id) : TimekeepingKioskSession.where(company_id: company.id).order(:id).last }
  end

  def reviews(type)
    in_company { TimekeepingShiftException.where(company_id: company.id, exception_type: type).order(:id).to_a }
  end

  def punch_time
    Time.zone.parse(response.parsed_body.dig("punch", "occurred_at"))
  end

  def problem
    @session.dig("worker", "last_action_problem")
  end

  def clock_in_at!(local, key: "in-#{SecureRandom.hex(4)}")
    at(local) do
      sign_in!
      expect(kiosk_post("clock/in", { action_key: key })).to have_http_status(:created), response.body
    end
    key
  end

  def expire_grant_and_sweep!(local)
    at(local) { TimekeepingKioskIntentSweepJob.perform_now }
  end

  describe "sign-in" do
    it "returns a commit grant whose digest alone is stored, expiring 20 minutes after sign-in" do
      at("2026-12-07 07:00") { sign_in! }
      expect(@session["commit_grant"]["expires_at"]).to eq(guam.parse("2026-12-07 07:20").iso8601(3))
      row = session_row
      expect(row.commit_grant_digest).to eq(Digest::SHA256.hexdigest(@grant))
      expect(row.commit_grant_expires_at).to eq(guam.parse("2026-12-07 07:20"))
      expect(problem).to be_nil
    end
  end

  describe "intents" do
    it "records a notice idempotently, writes no timecard row and refuses a repeat with another kind" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("k-1")
        intent!("k-1")
        expect(kiosk_post("actions/intent", { action_key: "k-1", kind: "clock_out", elapsed_ms: 0 })).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("clock_action_key_reused")
      end
      intent = intent_for("k-1")
      expect(intent).to have_attributes(action_kind: "clock_in", created_by: "notice", timing_trusted: true, elapsed_ms: 0,
        commit_due_at: guam.parse("2026-12-07 07:00:05"), outcome: nil)
      in_company do
        expect(TimekeepingKioskActionIntent.count).to eq(1)
        expect(TimekeepingShift.count).to eq(0)
        expect(TimekeepingPunch.count).to eq(0)
        expect(TimekeepingClockAction.count).to eq(0)
      end
    end

    it "keeps a late notice for display only" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("k-late", elapsed_ms: 12_000)
      end
      expect(intent_for("k-late")).to have_attributes(timing_trusted: false, commit_due_at: guam.parse("2026-12-07 07:00"))
    end

    it "refuses an unknown kind, a bad elapsed_ms and an expired session" do
      at("2026-12-07 07:00") do
        sign_in!
        expect(kiosk_post("actions/intent", { action_key: "k", kind: "leaving", elapsed_ms: 0 })).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_action_kind")
        expect(kiosk_post("actions/intent", { action_key: "k", kind: "clock_in", elapsed_ms: -1 })).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_elapsed_ms")
      end
      at("2026-12-07 07:02:01") do
        expect(kiosk_post("actions/intent", { action_key: "k", kind: "clock_in", elapsed_ms: 0 })).to have_http_status(:unauthorized)
        expect(response.parsed_body["code"]).to eq("kiosk_session_expired")
      end
    end
  end

  describe "the recorded time" do
    it "saves a commit 4 minutes after a trusted notice at the countdown's end, on the grant, with a late review" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("in-4")
      end
      at("2026-12-07 07:04:05") do
        expect(kiosk_post("clock/in", { action_key: "in-4" }, token: @token, grant: @grant, attended: false))
          .to have_http_status(:created), response.body
        expect(punch_time).to eq(guam.parse("2026-12-07 07:00:05"))
        expect(response.parsed_body["review_exceptions"].map { |row| row["exception_type"] }).to eq([ "late_delivery_review" ])
      end
      review = reviews("late_delivery_review").sole
      expect(review.metadata).to include("action_kind" => "clock_in", "timing_trusted" => true, "queued_ms" => 0,
        "recorded_at" => guam.parse("2026-12-07 07:00:05").iso8601(6))
      expect(review).to have_attributes(capture_channel: "kiosk", actor_user_id: nil, kiosk_device_id: @device[:id].to_i)
      expect(review.client_action_key).to start_with("internal/kiosk/late_delivery_review/")
      expect(intent_for("in-4")).to have_attributes(outcome: "committed", outcome_attended: false, clock_action_id: be_present)
    end

    it "saves a commit 90 seconds late at the countdown's end without a review" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("in-90")
      end
      at("2026-12-07 07:01:35") do
        expect(kiosk_post("clock/in", { action_key: "in-90" })).to have_http_status(:created), response.body
        expect(punch_time).to eq(guam.parse("2026-12-07 07:00:05"))
      end
      expect(reviews("late_delivery_review")).to be_empty
    end

    it "records the default 2-minute threshold on a late review and in its reason" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("in-default")
      end
      at("2026-12-07 07:04:05") { kiosk_post("clock/in", { action_key: "in-default" }, token: @token, grant: @grant, attended: false) }
      review = reviews("late_delivery_review").sole
      expect(review.metadata).to include("threshold_seconds" => 120)
      expect(review.reason).to include("reached the server more than 2 minutes after the time it was saved at")
    end

    # p1.08 B5: late_delivery_review_seconds is the company's setting.
    it "reviews a commit 90 seconds late under a 60-second setting, naming the threshold" do
      in_company { TimekeepingPolicySetting.create!(company: company, late_delivery_review_seconds: 60) }
      at("2026-12-07 07:00") do
        sign_in!
        intent!("in-60")
      end
      at("2026-12-07 07:01:35") { expect(kiosk_post("clock/in", { action_key: "in-60" })).to have_http_status(:created) }
      review = reviews("late_delivery_review").sole
      expect(review.metadata).to include("threshold_seconds" => 60)
      expect(review.reason).to eq("A kiosk clock-in reached the server more than 1 minute after the time it was saved at, " \
        "so a manager should check the time.")
    end

    it "lets a 4-minute-late commit through without a review under a 10-minute setting" do
      in_company { TimekeepingPolicySetting.create!(company: company, late_delivery_review_seconds: 600) }
      at("2026-12-07 07:00") do
        sign_in!
        intent!("in-600")
      end
      at("2026-12-07 07:04:05") do
        expect(kiosk_post("clock/in", { action_key: "in-600" }, token: @token, grant: @grant, attended: false))
          .to have_http_status(:created), response.body
      end
      expect(reviews("late_delivery_review")).to be_empty
      expect(Timekeeping::Kiosk.new.send(:threshold_label, 90)).to eq("1 minute 30 seconds")
      expect(Timekeeping::Kiosk.new.send(:threshold_label, 600)).to eq("10 minutes")
    end

    it "keeps the arrival time for a commit within 10 seconds of the count's end" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("in-now")
      end
      at("2026-12-07 07:00:12") do
        expect(kiosk_post("clock/in", { action_key: "in-now" })).to have_http_status(:created)
        expect(punch_time).to eq(guam.parse("2026-12-07 07:00:12"))
      end
    end

    it "places a commit with no notice by queued_ms, with an untrusted late review" do
      at("2026-12-07 07:00") { sign_in! }
      at("2026-12-07 07:05") do
        expect(kiosk_post("clock/in", { action_key: "in-q", queued_ms: 240_000 }, token: nil, grant: @grant))
          .to have_http_status(:created), response.body
        expect(punch_time).to eq(guam.parse("2026-12-07 07:01"))
      end
      expect(reviews("late_delivery_review").sole.metadata).to include("timing_trusted" => false, "queued_ms" => 240_000)
      expect(intent_for("in-q")).to have_attributes(created_by: "commit", outcome: "committed", outcome_attended: true,
        commit_due_at: guam.parse("2026-12-07 07:01"), timing_trusted: false)
    end

    it "refuses queued_ms over 20 minutes" do
      at("2026-12-07 07:00") do
        sign_in!
        expect(kiosk_post("clock/in", { action_key: "in-big", queued_ms: 3_600_000 })).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_queued_ms")
      end
    end

    it "never records a time before the session started" do
      at("2026-12-07 07:00") { sign_in! }
      at("2026-12-07 07:19") do
        expect(kiosk_post("clock/in", { action_key: "in-clamp", queued_ms: 1_200_000 }, token: nil, grant: @grant))
          .to have_http_status(:created), response.body
        expect(punch_time).to eq(guam.parse("2026-12-07 07:00"))
      end
      expect(reviews("late_delivery_review").sole.metadata["recorded_at"]).to eq(guam.parse("2026-12-07 07:00").iso8601(6))
    end

    # The adversarial case [R4-B1e]: a notice at meal minute 29:00 and a
    # commit held back 15 minutes ends the break at 29:05, not 44:05, and a
    # manager hears about it. (Unpaid since Dec 26, 2026, like any lunch.)
    it "ends a held-back meal at the countdown's end and sends it to the manager" do
      clock_in_at!("2026-12-07 07:00")
      at("2026-12-07 11:00") do
        sign_in!
        expect(kiosk_post("breaks/start", { action_key: "meal", break_type: "unpaid_meal" })).to have_http_status(:created)
      end
      break_id = response.parsed_body.dig("break", "id")
      at("2026-12-07 11:29") do
        sign_in!
        intent!("meal-end", "break_end")
      end
      at("2026-12-07 11:44:05") do
        expect(kiosk_post("breaks/end", { action_key: "meal-end" }, token: nil, grant: @grant, attended: false))
          .to have_http_status(:ok), response.body
        expect(response.parsed_body["break"]).to include("paid" => false, "duration_seconds" => 29 * 60 + 5,
          "ended_at" => guam.parse("2026-12-07 11:29:05").iso8601)
      end
      expect(reviews("late_delivery_review").sole.metadata).to include("action_kind" => "break_end", "break_id" => break_id,
        "timing_trusted" => true)
    end

    it "refuses a commit whose key names another kind or another session's intent" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("in-kind", "clock_out")
        expect(kiosk_post("clock/in", { action_key: "in-kind" })).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("clock_action_key_reused")
        intent!("in-other")
      end
      at("2026-12-07 07:01") do
        sign_in!
        expect(kiosk_post("clock/in", { action_key: "in-other" })).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("clock_action_key_reused")
      end
      in_company { expect(TimekeepingShift.count).to eq(0) }
      # Neither someone else's intent nor this one is marked refused.
      expect(intent_for("in-other").outcome).to be_nil
      expect(intent_for("in-kind").outcome).to be_nil
    end
  end

  describe "the commit grant" do
    it "answers 401 once the grant has expired" do
      at("2026-12-07 07:00") { sign_in! }
      at("2026-12-07 07:20") do
        expect(kiosk_post("clock/in", { action_key: "late" }, token: nil, grant: @grant)).to have_http_status(:unauthorized)
        expect(response.parsed_body["code"]).to eq("kiosk_session_expired")
      end
    end

    it "delivers one action, and a retry of that action replays before the single-action rule" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("one")
      end
      at("2026-12-07 07:05") do
        expect(kiosk_post("clock/in", { action_key: "one" }, token: nil, grant: @grant)).to have_http_status(:created)
        expect(kiosk_post("clock/in", { action_key: "one" }, token: nil, grant: @grant)).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(kiosk_post("clock/out", { action_key: "two" }, token: nil, grant: @grant)).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("commit_grant_used")
      end
      in_company { expect(TimekeepingShift.active.count).to eq(1) }
    end

    it "never delivers on a revoked session" do
      at("2026-12-07 07:00") { sign_in! }
      # Extend for a worker who can't clock in revokes the session.
      employee.update!(termination_date: Date.new(2026, 12, 6))
      at("2026-12-07 07:01") do
        expect(kiosk_post("sessions/extend")).to have_http_status(:forbidden)
      end
      expect(session_row).to have_attributes(status: "revoked", commit_grant_revoked_at: nil)
      employee.update!(termination_date: nil)
      at("2026-12-07 07:02") do
        expect(kiosk_post("clock/in", { action_key: "rev" }, token: nil, grant: @grant)).to have_http_status(:unauthorized)
        expect(response.parsed_body["code"]).to eq("kiosk_session_expired")
      end
    end
  end

  describe "revoking grants on ended sessions [R4-B1a]" do
    def worker_done!
      at("2026-12-07 07:00") do
        sign_in!
        expect(kiosk_post("sessions/end")).to have_http_status(:ok)
      end
      expect(session_row).to have_attributes(status: "ended", ended_reason: "worker_done")
    end

    def expect_grant_refused!(reason)
      expect(session_row(@session_id)).to have_attributes(commit_grant_revoked_reason: reason, commit_grant_revoked_at: be_present)
      at("2026-12-07 07:05") do
        expect(kiosk_post("clock/in", { action_key: "after-#{reason}" }, token: nil, grant: @grant)).to have_http_status(:unauthorized)
        expect(response.parsed_body["code"]).to eq("kiosk_session_expired")
      end
    end

    it "kills the grant when the PIN is reset after the worker tapped Done" do
      worker_done!
      @session_id = session_row.id
      at("2026-12-07 07:03") { assign_pin!(employee) }
      expect_grant_refused!("pin_reset")
    end

    it "kills the grant when every PIN is rotated" do
      worker_done!
      @session_id = session_row.id
      at("2026-12-07 07:03") do
        post "/api/v1/admin/timekeeping_kiosks/workers/pins/assign_all", params: { rotate_valid: true, confirm: "ROTATE 1" }.to_json,
          headers: admin_headers
        expect(response).to have_http_status(:ok), response.body
      end
      expect_grant_refused!("pin_reset")
    end

    it "kills the grant when the credential is disabled, after the next worker signed in" do
      other = create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz")
      assign!(other)
      other_pin = assign_pin!(other)
      at("2026-12-07 07:00") { sign_in! }
      @session_id = session_row.id
      grant = @grant
      at("2026-12-07 07:01") { sign_in!(pin: other_pin) }
      expect(session_row(@session_id)).to have_attributes(status: "ended", ended_reason: "superseded_by_next_worker")
      @grant = grant
      at("2026-12-07 07:03") do
        post "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/credential/disable", params: {}.to_json, headers: admin_headers
        expect(response).to have_http_status(:ok), response.body
      end
      expect_grant_refused!("credential_disabled")
    end

    it "kills the grant when the credential is updated in worker number + PIN mode" do
      KioskSpecHelpers.use_worker_code_and_pin!(company, actor: admin)
      at("2026-12-07 06:59") do
        put "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/credential", params: { worker_code: "4040", pin: "2468" }.to_json,
          headers: admin_headers
        expect(response).to have_http_status(:ok), response.body
      end
      at("2026-12-07 07:00") do
        post "/api/v1/kiosk/sessions", params: { worker_code: "4040", pin: "2468" }.to_json,
          headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => @device[:token] }
        expect(response).to have_http_status(:created), response.body
        @grant = response.parsed_body.dig("commit_grant", "token")
        @token = response.parsed_body["session_token"]
        expect(kiosk_post("sessions/end")).to have_http_status(:ok)
      end
      @session_id = session_row.id
      at("2026-12-07 07:03") do
        put "/api/v1/admin/timekeeping_kiosks/workers/#{employee.id}/credential", params: { worker_code: "4040", pin: "1357" }.to_json,
          headers: admin_headers
        expect(response).to have_http_status(:ok), response.body
      end
      expect_grant_refused!("credential_updated")
    end

    it "kills the device's grants when the tablet is revoked" do
      worker_done!
      @session_id = session_row.id
      at("2026-12-07 07:03") do
        post "/api/v1/admin/timekeeping_kiosks/#{@device[:id]}/revoke", params: {}.to_json, headers: admin_headers
        expect(response).to have_http_status(:ok), response.body
      end
      expect(session_row(@session_id)).to have_attributes(commit_grant_revoked_reason: "device_revoked")
    end

    it "refuses a grant from before the PIN reset even when the revoke was missed" do
      worker_done!
      allow_any_instance_of(Timekeeping::Kiosk).to receive(:revoke_commit_grants_for_subject!).and_return(0)
      at("2026-12-07 07:03") { assign_pin!(employee) }
      expect(session_row.commit_grant_revoked_at).to be_nil
      at("2026-12-07 07:05") do
        expect(kiosk_post("clock/in", { action_key: "backstop" }, token: nil, grant: @grant)).to have_http_status(:unauthorized)
      end
    end

    it "refuses changing the grant and a second revocation in the session trigger" do
      worker_done!
      row = session_row
      in_company do
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { row.update_columns(commit_grant_digest: "f" * 64) }
        end.to raise_error(ActiveRecord::StatementInvalid, /identity is immutable/)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { row.update_columns(commit_grant_expires_at: row.commit_grant_expires_at - 1.minute) }
        end.to raise_error(ActiveRecord::StatementInvalid, /identity is immutable/)
        row.update_columns(commit_grant_revoked_at: Time.current, commit_grant_revoked_reason: "pin_reset")
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { row.update_columns(commit_grant_revoked_reason: "device_revoked") }
        end.to raise_error(ActiveRecord::StatementInvalid, /written once/)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { row.update_columns(ended_reason: "other") }
        end.to raise_error(ActiveRecord::StatementInvalid, /cannot be modified/)
      end
    end
  end

  describe "cancel and failed, without raw ids [R4-B1b]" do
    it "refuses raw session ids in the body and finds the intent only in the authenticated session" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("c-1")
        %w[session_id kiosk_session_id].each do |field|
          expect(kiosk_post("actions/c-1/cancel", { reason: "canceled", field => session_row.id })).to have_http_status(:unprocessable_entity)
          expect(response.parsed_body["code"]).to eq("forbidden_kiosk_identifiers")
          expect(kiosk_post("actions/c-1/failed", { kind: "clock_in", queued_ms: 0, field => session_row.id }))
            .to have_http_status(:unprocessable_entity)
          expect(response.parsed_body["code"]).to eq("forbidden_kiosk_identifiers")
        end
        expect(kiosk_post("actions/c-1/cancel", { reason: "canceled" }, token: nil)).to have_http_status(:unauthorized)
      end
      first_grant = @grant
      at("2026-12-07 07:01") do
        sign_in!
        expect(kiosk_post("actions/c-1/cancel", { reason: "canceled" }, token: nil, grant: @grant)).to have_http_status(:not_found)
        expect(response.parsed_body["code"]).to eq("intent_not_found")
        expect(kiosk_post("actions/c-1/cancel", { reason: "slept" }, token: nil, grant: first_grant)).to have_http_status(:accepted)
        expect(kiosk_post("actions/c-1/cancel", { reason: "canceled" }, token: nil, grant: first_grant)).to have_http_status(:accepted)
      end
      expect(intent_for("c-1")).to have_attributes(outcome: "dropped", outcome_reason: "slept")
    end

    it "cancels with the session token and never overwrites an outcome" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("c-2")
        expect(kiosk_post("actions/c-2/cancel", { reason: "canceled" })).to have_http_status(:accepted)
        expect(kiosk_post("actions/c-2/cancel", { reason: "closed_mid_count" })).to have_http_status(:accepted)
      end
      expect(intent_for("c-2")).to have_attributes(outcome: "canceled", outcome_reason: "canceled")
      at("2026-12-07 07:25") do
        expect(kiosk_post("actions/c-2/failed", { kind: "clock_in", queued_ms: 0 }, token: nil, grant: @grant)).to have_http_status(:accepted)
      end
      expect(intent_for("c-2").outcome).to eq("canceled")
    end

    it "changes nothing while the grant is live, then marks the intent unresolved or creates one" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("f-1")
      end
      at("2026-12-07 07:19") do
        expect(kiosk_post("actions/f-1/failed", { kind: "clock_in", queued_ms: 0 }, token: nil, grant: @grant)).to have_http_status(:accepted)
        expect(response.parsed_body).to eq("state" => "grant_live")
      end
      expect(intent_for("f-1").outcome).to be_nil
      at("2026-12-07 07:21") do
        expect(kiosk_post("actions/f-1/failed", { kind: "clock_out", queued_ms: 0 }, token: nil, grant: @grant)).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("clock_action_key_reused")
        expect(kiosk_post("actions/f-1/failed", { kind: "clock_in", queued_ms: 0 }, token: nil, grant: @grant)).to have_http_status(:accepted)
        expect(kiosk_post("actions/f-2/failed", { kind: "clock_in", queued_ms: 30_000 }, token: nil, grant: @grant))
          .to have_http_status(:accepted)
      end
      expect(intent_for("f-1")).to have_attributes(outcome: "unresolved", outcome_reason: "tablet_gave_up")
      expect(intent_for("f-2")).to have_attributes(created_by: "failure_report", outcome: "unresolved", timing_trusted: false,
        commit_due_at: guam.parse("2026-12-07 07:20:30"))
    end

    it "settles a commit and a failure report at the grant's expiry one way only" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("race-a")
      end
      # The commit first: /failed then finds an outcome.
      at("2026-12-07 07:19:59") do
        expect(kiosk_post("clock/in", { action_key: "race-a" }, token: nil, grant: @grant)).to have_http_status(:created)
      end
      at("2026-12-07 07:20") do
        expect(kiosk_post("actions/race-a/failed", { kind: "clock_in", queued_ms: 0 }, token: nil, grant: @grant)).to have_http_status(:accepted)
      end
      expect(intent_for("race-a").outcome).to eq("committed")
    end

    it "settles a failure report before a late commit as unresolved with nothing on the timecard" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("race-b")
      end
      at("2026-12-07 07:20") do
        expect(kiosk_post("actions/race-b/failed", { kind: "clock_in", queued_ms: 0 }, token: nil, grant: @grant)).to have_http_status(:accepted)
        expect(kiosk_post("clock/in", { action_key: "race-b" }, token: nil, grant: @grant)).to have_http_status(:unauthorized)
      end
      expect(intent_for("race-b").outcome).to eq("unresolved")
      in_company { expect(TimekeepingShift.count).to eq(0) }
    end
  end

  describe "refusals that survive a 4xx [R4-B1d]" do
    it "records meal_relief_required on the intent, and tells the worker only when nobody was there" do
      BreakPolicyHelpers.offer_rest_and_ask_meal_relief!(company) # the question is opt-in (W-B1)
      clock_in_at!("2026-12-07 07:00")
      at("2026-12-07 11:00") do
        sign_in!
        expect(kiosk_post("breaks/start", { action_key: "meal", break_type: "unpaid_meal" })).to have_http_status(:created)
      end
      at("2026-12-07 11:35") do
        sign_in!
        intent!("meal-there", "break_end")
        expect(kiosk_post("breaks/end", { action_key: "meal-there" })).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("meal_relief_required")
      end
      expect(intent_for("meal-there")).to have_attributes(outcome: "refused", outcome_reason: "meal_relief_required",
        outcome_attended: true)
      at("2026-12-07 11:36") { sign_in! }
      expect(problem).to be_nil

      at("2026-12-07 11:37") do
        sign_in!
        intent!("meal-away", "break_end")
        expect(kiosk_post("breaks/end", { action_key: "meal-away" }, attended: false)).to have_http_status(:unprocessable_entity)
      end
      expect(intent_for("meal-away")).to have_attributes(outcome: "refused", outcome_attended: false)
      at("2026-12-07 11:40") { sign_in! }
      expect(problem).to include("state" => "not_saved", "action_kind" => "break_end", "can_report_leaving" => false)
    end

    it "records a refusal raised before the session's intent existed, from the lock helper's context" do
      at("2026-12-07 07:00") { sign_in! }
      employee.update!(termination_date: Date.new(2026, 12, 6))
      at("2026-12-07 07:05") do
        expect(kiosk_post("clock/in", { action_key: "term" }, token: nil, grant: @grant, attended: false)).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("worker_ineligible")
      end
      expect(intent_for("term")).to have_attributes(created_by: "commit", outcome: "refused", outcome_reason: "worker_ineligible",
        outcome_attended: false)
    end

    it "records assignment_changed, a 409 raised inside the action" do
      category = in_company do
        Timekeeping::Assignments.new.create_work_category!(company: company, params: { name: "Line cook", code: "LC" }, authorize: auth)[:id]
      end
      in_company do
        Timekeeping::Assignments.new.assign_worker!(company: company, employee_id: employee.id, authorize: auth,
          params: { site_ids: [ @site ], primary_site_id: @site, work_category_ids: [ category ] })
      end
      at("2026-12-07 07:00") do
        sign_in!
        intent!("stale-choice")
        expect(kiosk_post("clock/in", { action_key: "stale-choice", work_category_id: category, assignment_version: 1 }))
          .to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("assignment_changed")
      end
      expect(intent_for("stale-choice")).to have_attributes(outcome: "refused", outcome_reason: "assignment_changed")
    end

    it "records a stored 409 in the punch's own transaction" do
      clock_in_at!("2026-12-07 07:00")
      at("2026-12-07 08:00") do
        sign_in!
        intent!("again")
        expect(kiosk_post("clock/in", { action_key: "again" }, attended: false)).to have_http_status(:conflict)
      end
      expect(intent_for("again")).to have_attributes(outcome: "refused", outcome_reason: "already_clocked_in", outcome_attended: false)
    end

    it "never marks an open intent refused for a 422 that carried only the device token" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("pre-auth")
        expect(kiosk_post("clock/in", { action_key: "pre-auth", queued_ms: 3_600_000 }, token: nil)).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_queued_ms")
        expect(kiosk_post("clock/in", { action_key: "pre-auth", queued_ms: "soon" }, token: "not-a-session"))
          .to have_http_status(:unprocessable_entity)
      end
      expect(intent_for("pre-auth").outcome).to be_nil
      in_company { expect(TimekeepingKioskActionIntent.where(company_id: company.id).count).to eq(1) }
    end

    it "answers 401 for an expired grant on an archived site, and records site_archived for a live session" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("arch-live")
      end
      # archive_site! refuses sites with active kiosks; set archived directly to test defense-in-depth on in-flight grants.
      in_company { TimekeepingSite.find(@site).update!(status: "archived", archived_at: Time.current, archived_by_user: admin) }
      at("2026-12-07 07:01") do
        expect(kiosk_post("clock/in", { action_key: "arch-live" }, attended: false)).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("site_archived")
        expect(kiosk_post("clock/in", { action_key: "arch-new" }, grant: @grant, token: nil)).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("site_archived")
      end
      expect(intent_for("arch-live")).to have_attributes(outcome: "refused", outcome_reason: "site_archived", outcome_attended: false)
      expect(intent_for("arch-new")).to have_attributes(created_by: "commit", outcome: "refused", outcome_reason: "site_archived")
      at("2026-12-07 07:21") do
        expect(kiosk_post("clock/in", { action_key: "arch-late" }, grant: @grant, token: nil)).to have_http_status(:unauthorized)
        expect(response.parsed_body["code"]).to eq("kiosk_session_expired")
      end
      in_company { expect(TimekeepingKioskActionIntent.find_by(company_id: company.id, action_key: "arch-late")).to be_nil }
    end

    it "refuses a commit onto an intent that already settled, without writing a punch" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("settled")
        expect(kiosk_post("actions/settled/cancel", { reason: "canceled" })).to have_http_status(:accepted)
        expect(kiosk_post("clock/in", { action_key: "settled" })).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("clock_action_key_reused")
      end
      expect(intent_for("settled")).to have_attributes(outcome: "canceled", outcome_reason: "canceled")
      in_company { expect(TimekeepingShift.count).to eq(0) }
    end

    it "adopts the row a concurrent notice inserted first, and refuses it when it is still open" do
      at("2026-12-07 07:00") { sign_in! }
      employee.update!(termination_date: Date.new(2026, 12, 6))
      service = Timekeeping::Kiosk.new
      real_insert = service.method(:insert_intent!)
      raced = false
      allow(service).to receive(:insert_intent!) do |attributes, match:|
        unless raced
          raced = true
          TimekeepingKioskActionIntent.create!(attributes.except(:outcome, :outcome_reason, :outcome_attended, :outcome_at)
            .merge(created_by: "notice", elapsed_ms: 0, timing_trusted: true,
              commit_due_at: attributes[:received_at] + Timekeeping::KioskDelivery::COUNTDOWN))
        end
        real_insert.call(attributes, match: match)
      end
      at("2026-12-07 07:05") do
        error = Timekeeping::Kiosk::ForbiddenError.new("worker_ineligible", "No")
        error.kiosk_context = { kiosk_session_id: session_row.id, clock_subject_id: session_row.clock_subject_id,
                                employee_id: employee.id }
        expect(service.record_intent_refusal!(company_id: company.id, device_id: @device[:id], device_token: @device[:token],
          action_key: "raced", kind: "clock_in", error: error, attended: true)).to be(true)
      end
      expect(raced).to be(true)
      expect(intent_for("raced")).to have_attributes(created_by: "notice", outcome: "refused", outcome_reason: "worker_ineligible")
    end

    it "leaves the outcome null while the module is off, and the sweep marks it unresolved later" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("off")
      end
      in_company do
        ModuleSwitch.turn_off!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, reason: "Spec pause",
          expected_id: CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::Kiosk::SWITCH_KEY).id)
      end
      at("2026-12-07 07:01") do
        expect(kiosk_post("clock/in", { action_key: "off" })).to have_http_status(:not_found)
      end
      expect(intent_for("off").outcome).to be_nil
      expire_grant_and_sweep!("2026-12-07 07:25:01")
      expect(intent_for("off")).to have_attributes(outcome: "unresolved", outcome_reason: "sweep")
    end
  end

  describe "a forgotten clock-out, then a new shift [R4-B1d]" do
    it "returns a new session that can clock in, live or on its own grant, and never stores its tokens" do
      clock_in_at!("2026-12-06 07:00")
      at("2026-12-07 07:00") do
        sign_in!
        expect(kiosk_post("clock/out", { action_key: "forgot", shift_check: "forgot_clock_out" })).to have_http_status(:ok)
      end
      next_session = response.parsed_body.fetch("next_session")
      old_session = in_company { TimekeepingKioskSession.where(company_id: company.id).order(:id).to_a[-2] }
      expect(old_session).to have_attributes(status: "ended", ended_reason: "replaced_for_new_shift")
      expect(next_session.keys).to contain_exactly("token", "expires_at", "session_max_expires_at", "commit_grant")
      expect(session_row).to have_attributes(status: "active", commit_grant_digest: Digest::SHA256.hexdigest(next_session.dig("commit_grant", "token")))
      stored = in_company { TimekeepingClockAction.find_by!(action_key: "forgot") }
      expect(stored.outcome_payload).not_to have_key("next_session")
      expect(stored.outcome_payload.to_json).not_to include(next_session["token"])

      at("2026-12-07 07:00:30") do
        expect(kiosk_post("clock/out", { action_key: "forgot", shift_check: "forgot_clock_out" }, token: next_session["token"]))
          .to have_http_status(:ok)
        expect(response.parsed_body).not_to have_key("next_session")
      end

      at("2026-12-07 07:04") do
        expect(kiosk_post("clock/in", { action_key: "new-shift" }, token: next_session["token"],
          grant: next_session.dig("commit_grant", "token"))).to have_http_status(:created), response.body
      end
    end
  end

  describe "a forgotten clock-out at the tablet's setup end" do
    it "starts no next session once the device's own expiry has passed, and leaves the old one alone" do
      at("2026-12-07 07:00") { sign_in! }
      session = session_row
      in_company do
        device = TimekeepingKioskDevice.find(@device[:id])
        device.update_columns(expires_at: guam.parse("2026-12-07 07:00:30"))
        site = TimekeepingSite.find(@site)
        service = Timekeeping::Kiosk.new
        at("2026-12-07 07:01") do
          expect(service.send(:replace_session_for_new_shift!, company, device, session, site)).to be_nil
        end
        result = Timekeeping::Kiosk::Result.new(status_code: 200, payload: { "ok" => true }, replayed: false)
        expect(service.send(:with_next_session, result, nil)).to equal(result)
        expect(TimekeepingKioskSession.where(company_id: company.id).count).to eq(1)
        expect(session.reload.status).to eq("active")
      end
    end
  end

  describe "the sweep" do
    it "marks an intent unresolved 5 minutes after its grant and not before, with no tenant scope" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("sw")
      end
      expire_grant_and_sweep!("2026-12-07 07:25")
      expect(intent_for("sw").outcome).to be_nil
      at("2026-12-07 07:25:01") do
        expect(TenantScope.current).to be_nil
        TimekeepingKioskIntentSweepJob.perform_now
      end
      expect(intent_for("sw")).to have_attributes(outcome: "unresolved", outcome_reason: "sweep")
    end
  end

  describe "the sweep's company gates" do
    def open_intent!(key, local)
      at(local) do
        sign_in!
        intent!(key)
      end
    end

    it "sweeps a module-off company, and skips practice copies and inactive companies" do
      open_intent!("gate", "2026-12-07 07:00")
      in_company do
        ModuleSwitch.turn_off!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, reason: "Spec pause",
          expected_id: CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::Kiosk::SWITCH_KEY).id)
      end
      expire_grant_and_sweep!("2026-12-07 07:26")
      expect(intent_for("gate")).to have_attributes(outcome: "unresolved", outcome_reason: "sweep")
    end

    it "leaves an open intent alone for an inactive company" do
      open_intent!("skip", "2026-12-07 07:00")
      TenantScope.as_system(reason: "Spec: deactivate the company") { company.update_columns(active: false) }
      expire_grant_and_sweep!("2026-12-07 07:26")
      expect(intent_for("skip").outcome).to be_nil
    end

    it "sweeps a real (non-demo) company's abandoned intents too" do
      open_intent!("sweep-live", "2026-12-07 07:00")
      allow_any_instance_of(Company).to receive(:demo?).and_return(false)
      expire_grant_and_sweep!("2026-12-07 07:26")
      expect(intent_for("sweep-live")).to have_attributes(outcome: "unresolved", outcome_reason: "sweep")
    end

    it "leaves an open intent alone for a practice copy" do
      open_intent!("skip-copy", "2026-12-07 07:00")
      allow_any_instance_of(Company).to receive(:practice_copy?).and_return(true)
      expire_grant_and_sweep!("2026-12-07 07:26")
      expect(intent_for("skip-copy").outcome).to be_nil
    end
  end

  describe "last_action_problem (spec 8.10)" do
    it "tells the worker on any tablet: unknown, then not saved, with I'm going home now once it's 30 minutes old" do
      second = pair_kiosk!("Back Door")
      at("2026-12-07 07:00") do
        sign_in!
        intent!("lost")
      end
      at("2026-12-07 07:10") { sign_in!(device: second) }
      expect(problem).to eq("state" => "unknown", "action_kind" => "clock_in",
        "at" => guam.parse("2026-12-07 07:00:05").iso8601, "can_report_leaving" => false)
      expire_grant_and_sweep!("2026-12-07 07:26")
      at("2026-12-07 07:27") { sign_in!(device: second) }
      expect(problem).to include("state" => "not_saved", "can_report_leaving" => false)
      at("2026-12-07 07:30:05") { sign_in!(device: second) }
      expect(problem).to include("state" => "not_saved", "can_report_leaving" => true)
    end

    it "says saved_late once, at the first sign-in after a save the worker didn't see" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("late")
      end
      at("2026-12-07 07:06") do
        expect(kiosk_post("clock/in", { action_key: "late" }, token: nil, grant: @grant, attended: false)).to have_http_status(:created)
      end
      at("2026-12-07 08:00") { sign_in! }
      expect(problem).to include("state" => "saved_late", "action_kind" => "clock_in")
      at("2026-12-07 09:00") { sign_in! }
      expect(problem).to be_nil
    end

    it "skips a canceled intent and one a manager marked handled" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("old")
      end
      expire_grant_and_sweep!("2026-12-07 07:26")
      at("2026-12-07 07:30") do
        sign_in!
        intent!("canceled")
        expect(kiosk_post("actions/canceled/cancel", { reason: "canceled" })).to have_http_status(:accepted)
      end
      at("2026-12-07 07:31") { sign_in! }
      expect(problem).to include("state" => "not_saved", "at" => guam.parse("2026-12-07 07:00:05").iso8601)
      post "/api/v1/admin/timekeeping_kiosks/unsaved_actions/#{intent_for('old').id}/handle", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      at("2026-12-07 07:32") { sign_in! }
      expect(problem).to be_nil
    end
  end

  describe "I'm going home now [CU4-S3]" do
    def lose_clock_in!
      at("2026-12-07 07:00") do
        sign_in!
        intent!("lost-in")
      end
      expire_grant_and_sweep!("2026-12-07 07:26")
    end

    it "saves a leaving report, ends the session, replays the same key and refuses a second" do
      lose_clock_in!
      at("2026-12-07 15:00") do
        sign_in!
        expect(problem).to include("state" => "not_saved", "can_report_leaving" => true)
        expect(kiosk_post("sessions/leaving_report", {}, key: "leave-1")).to have_http_status(:created), response.body
        expect(response.parsed_body).to eq("reported_at" => guam.parse("2026-12-07 15:00").iso8601)
        expect(kiosk_post("sessions/leaving_report", {}, key: "leave-1")).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
      end
      report = in_company { TimekeepingKioskLeavingReport.sole }
      expect(report).to have_attributes(intent_id: intent_for("lost-in").id, reported_at: guam.parse("2026-12-07 15:00"))
      expect(session_row).to have_attributes(status: "ended", ended_reason: "worker_done")
      in_company do
        expect(AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#leaving_report").count).to eq(1)
        expect(TimekeepingShift.count).to eq(0)
        expect(TimekeepingPunch.count).to eq(0)
      end
      at("2026-12-07 15:01") do
        sign_in!
        expect(problem).to include("state" => "not_saved", "can_report_leaving" => false)
        expect(kiosk_post("sessions/leaving_report", {}, key: "leave-2")).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("leaving_report_not_allowed")
      end
    end

    it "answers 401 to a request that carries only the device token, even for a key already reported" do
      lose_clock_in!
      at("2026-12-07 15:00") do
        sign_in!
        expect(kiosk_post("sessions/leaving_report", {}, key: "leave-dev")).to have_http_status(:created)
        expect(kiosk_post("sessions/leaving_report", {}, key: "leave-dev", token: nil)).to have_http_status(:unauthorized)
        expect(response.parsed_body["code"]).to eq("kiosk_session_unauthorized")
      end
    end

    it "refuses a clock-in lost only 20 minutes ago" do
      lose_clock_in!
      at("2026-12-07 07:26:30") do
        sign_in!
        expect(kiosk_post("sessions/leaving_report", {}, key: "leave-early")).to have_http_status(:conflict)
      end
    end

    it "refuses a worker who is clocked in" do
      lose_clock_in!
      clock_in_at!("2026-12-07 08:00")
      at("2026-12-07 15:00") do
        sign_in!
        expect(kiosk_post("sessions/leaving_report", {}, key: "leave-in")).to have_http_status(:conflict)
      end
    end

    it "refuses a saved_late notice" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("late-in")
      end
      at("2026-12-07 07:06") do
        expect(kiosk_post("clock/in", { action_key: "late-in" }, token: nil, grant: @grant, attended: false)).to have_http_status(:created)
      end
      at("2026-12-07 15:00") do
        sign_in!
        expect(problem).to include("state" => "saved_late")
        expect(kiosk_post("sessions/leaving_report", {}, key: "leave-late")).to have_http_status(:conflict)
      end
    end
  end

  describe "schema" do
    it "refuses a committed intent that names another company's clock action (M8b)" do
      at("2026-12-07 07:00") do
        sign_in!
        intent!("fk")
        expect(kiosk_post("clock/in", { action_key: "fk" })).to have_http_status(:created)
      end
      intent = intent_for("fk")
      other_company = create(:company, organization: organization, demo: true, payroll_environment: "live",
        subdomain_slug: "kiosk-delivery-fk",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-delivery-fk" })
      connection = ActiveRecord::Base.connection
      TenantScope.as_system(reason: "Spec: another company's clock action") do
        columns = TimekeepingClockAction.column_names - %w[id]
        copied = columns.map do |column|
          { "company_id" => other_company.id.to_s, "action_key" => "'foreign'", "punch_id" => "NULL", "shift_id" => "NULL",
            "outcome_kind" => "'rejected'", "response_status" => "409" }.fetch(column, column)
        end
        connection.execute("SET LOCAL session_replication_role = replica")
        foreign_id = connection.select_value(<<~SQL)
          INSERT INTO timekeeping_clock_actions (#{columns.join(', ')})
          SELECT #{copied.join(', ')} FROM timekeeping_clock_actions WHERE id = #{intent.clock_action_id} RETURNING id
        SQL
        connection.execute("SET LOCAL session_replication_role = origin")

        intent_columns = TimekeepingKioskActionIntent.column_names - %w[id]
        intent_copy = intent_columns.map do |column|
          { "action_key" => "'fk-2'", "clock_action_id" => foreign_id.to_s }.fetch(column, column)
        end
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            connection.execute(<<~SQL)
              INSERT INTO timekeeping_kiosk_action_intents (#{intent_columns.join(', ')})
              SELECT #{intent_copy.join(', ')} FROM timekeeping_kiosk_action_intents WHERE id = #{intent.id}
            SQL
          end
        end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_tk_kiosk_intents_clock_action/)
      end
    end
  end

  describe "Didn't save (admin)" do
    def lose!(key, at_local)
      at(at_local) do
        sign_in!
        intent!(key)
      end
    end

    it "lists open entries with the site, tablet, who was told and any leaving report, and Mark handled moves them" do
      lose!("lost-a", "2026-12-07 07:00")
      expire_grant_and_sweep!("2026-12-07 07:26")
      at("2026-12-07 15:00") do
        sign_in!
        expect(kiosk_post("sessions/leaving_report", {}, key: "leave-a")).to have_http_status(:created)
      end

      at("2026-12-07 15:05") do
        get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
        expect(response.parsed_body["unsaved_open_count"]).to eq(1)
        get "/api/v1/admin/timekeeping_kiosks/unsaved_actions", headers: admin_headers
      end
      expect(response).to have_http_status(:ok), response.body
      entry = response.parsed_body["unsaved_actions"].sole
      expect(entry).to include(
        "id" => intent_for("lost-a").id.to_s,
        "worker" => { "employee_id" => employee.id.to_s, "display_name" => employee.full_name },
        "action_kind" => "clock_in",
        "at" => guam.parse("2026-12-07 07:00:05").utc.iso8601,
        "outcome" => "unresolved",
        "outcome_reason" => "sweep",
        "site" => { "id" => @site.to_s, "name" => "Tamuning Clinic" },
        "tablet" => { "id" => @device[:id].to_s, "name" => "Counter Tablet" },
        "worker_told_at" => guam.parse("2026-12-07 15:00").utc.iso8601,
        "leaving_reported_at" => guam.parse("2026-12-07 15:00").utc.iso8601,
        "handled" => nil
      )
      expect(response.parsed_body["next_cursor"]).to be_nil

      post "/api/v1/admin/timekeeping_kiosks/unsaved_actions/#{entry['id']}/handle", params: { note: "Added the shift." }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("unsaved_action", "handled")).to include("by" => { "id" => admin.id.to_s, "name" => admin.name },
        "note" => "Added the shift.")
      post "/api/v1/admin/timekeeping_kiosks/unsaved_actions/#{entry['id']}/handle", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("already_handled")

      get "/api/v1/admin/timekeeping_kiosks/unsaved_actions", params: { state: "open" }, headers: admin_headers
      expect(response.parsed_body["unsaved_actions"]).to be_empty
      get "/api/v1/admin/timekeeping_kiosks/unsaved_actions", params: { state: "handled" }, headers: admin_headers
      expect(response.parsed_body["unsaved_actions"].map { |row| row["id"] }).to eq([ entry["id"] ])
      in_company do
        expect(AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#unsaved_action_handled", record_id: entry["id"].to_i).count)
          .to eq(1)
        expect(TimekeepingKioskActionIntentReview.sole).to have_attributes(actor_user_id: admin.id, note: "Added the shift.")
      end
    end

    it "pages 50 at a time with a cursor, newest first" do
      at("2026-12-07 07:00") { sign_in! }
      session = session_row
      in_company do
        51.times do |index|
          TimekeepingKioskActionIntent.create!(company: company, kiosk_device_id: @device[:id], kiosk_session: session,
            clock_subject_id: session.clock_subject_id, employee: employee, action_key: "bulk-#{index}", action_kind: "clock_out",
            created_by: "commit", received_at: guam.parse("2026-12-07 07:00"), commit_due_at: guam.parse("2026-12-07 07:00"),
            timing_trusted: false, grant_expires_at: session.commit_grant_expires_at, outcome: "dropped", outcome_reason: "slept",
            outcome_at: guam.parse("2026-12-07 07:00") + index.seconds)
        end
      end
      at("2026-12-07 08:00") do
        get "/api/v1/admin/timekeeping_kiosks/unsaved_actions", headers: admin_headers
        first_page = response.parsed_body
        expect(first_page["unsaved_actions"].size).to eq(50)
        expect(first_page["unsaved_actions"].first["id"]).to eq(intent_for("bulk-50").id.to_s)
        get "/api/v1/admin/timekeeping_kiosks/unsaved_actions", params: { cursor: first_page["next_cursor"] }, headers: admin_headers
        expect(response.parsed_body["unsaved_actions"].map { |row| row["id"] }).to eq([ intent_for("bulk-0").id.to_s ])
        expect(response.parsed_body["next_cursor"]).to be_nil
        get "/api/v1/admin/timekeeping_kiosks/unsaved_actions", params: { cursor: "nope" }, headers: admin_headers
        expect(response).to have_http_status(:unprocessable_entity)
        too_big = Base64.urlsafe_encode64("2026-12-07T07:00:00.000000Z|#{2**63}", padding: false)
        get "/api/v1/admin/timekeeping_kiosks/unsaved_actions", params: { cursor: too_big }, headers: admin_headers
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_cursor")
      end
    end

    it "refuses another company's entry and an entry that isn't a problem" do
      lose!("mine", "2026-12-07 07:00")
      at("2026-12-07 07:00:30") do
        expect(kiosk_post("clock/in", { action_key: "mine" })).to have_http_status(:created)
      end
      post "/api/v1/admin/timekeeping_kiosks/unsaved_actions/#{intent_for('mine').id}/handle", params: {}.to_json, headers: admin_headers
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("unsaved_action_not_found")

      other_company = create(:company, organization: organization, demo: true, payroll_environment: "live",
        subdomain_slug: "kiosk-delivery-other",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-delivery-other" })
      other_admin = create(:user, role: :super_admin, organization: organization, company: other_company, clerk_id: "user_kiosk_delivery_other")
      TenantScope.with_company(other_company.id) do
        ModuleSwitch.turn_on_for_demo!(other_company, Timekeeping::Kiosk::SWITCH_KEY, actor: other_admin, expected_id: nil)
      end
      lose!("theirs", "2026-12-07 08:00")
      expire_grant_and_sweep!("2026-12-07 08:26")
      post "/api/v1/admin/timekeeping_kiosks/unsaved_actions/#{intent_for('theirs').id}/handle", params: {}.to_json,
        headers: bearer(other_admin.clerk_id).merge("X-Company-Id" => other_company.id.to_s, "CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:not_found)
      expect(intent_for("theirs").review).to be_nil
    end

    it "refuses a note over 500 characters" do
      lose!("noted", "2026-12-07 07:00")
      expire_grant_and_sweep!("2026-12-07 07:26")
      post "/api/v1/admin/timekeeping_kiosks/unsaved_actions/#{intent_for('noted').id}/handle", params: { note: "x" * 501 }.to_json,
        headers: admin_headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_note")
    end
  end

  describe "ShiftReview's kiosk_unsaved_actions (spec 8.14)" do
    def reviewer!
      reviewer = create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin",
        clerk_id: "user_kiosk_delivery_reviewer")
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

    it "flags the worker's unsaved punches on the shift's dates until a manager marks them handled" do
      reviewer = reviewer!
      clock_in_at!("2026-12-07 07:00")
      shift_id = in_company { TimekeepingShift.sole.id }
      at("2026-12-07 10:00") do
        sign_in!
        intent!("lost-break", "break_start")
        expect(kiosk_post("actions/lost-break/cancel", { reason: "slept" })).to have_http_status(:accepted)
      end
      lost = intent_for("lost-break")

      at("2026-12-07 12:00") do
        get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: reviewer_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("shift", "kiosk_unsaved_actions")).to eq([
          { "id" => lost.id.to_s, "action_kind" => "break_start", "at" => guam.parse("2026-12-07 10:00:05").iso8601,
            "outcome" => "dropped", "outcome_reason" => "slept" }
        ])
        get "/api/v1/admin/timekeeping_reviews", headers: reviewer_headers(reviewer)
        expect(response).to have_http_status(:ok), response.body
        row = response.parsed_body["shifts"].find { |shift| shift["id"].to_s == shift_id.to_s }
        expect(row["kiosk_unsaved_actions"].map { |entry| entry["id"] }).to eq([ lost.id.to_s ])

        post "/api/v1/admin/timekeeping_kiosks/unsaved_actions/#{lost.id}/handle", params: {}.to_json, headers: admin_headers
        expect(response).to have_http_status(:ok)
        get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: reviewer_headers(reviewer)
        expect(response.parsed_body.dig("shift", "kiosk_unsaved_actions")).to eq([])
      end
    end

    it "rides on the decision and correction responses too" do
      reviewer = reviewer!
      clock_in_at!("2026-12-07 07:00")
      at("2026-12-07 08:00") do
        sign_in!
        expect(kiosk_post("clock/out", { action_key: "out-1" })).to have_http_status(:ok), response.body
        intent!("lost-meal", "break_start")
        expect(kiosk_post("actions/lost-meal/cancel", { reason: "slept" })).to have_http_status(:accepted)
      end
      lost = intent_for("lost-meal")
      shift_id = in_company { TimekeepingShift.sole.id }
      expected = [ { "id" => lost.id.to_s, "action_kind" => "break_start", "at" => guam.parse("2026-12-07 08:00:05").iso8601,
                     "outcome" => "dropped", "outcome_reason" => "slept" } ]

      at("2026-12-07 12:00") do
        get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: reviewer_headers(reviewer)
        token = response.parsed_body.dig("shift", "source_revision", "revision_token")
        post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/decisions", headers: reviewer_headers(reviewer),
          params: { action_key: "decide-1", review_status: "approved", reason: "Looks right.", expected_correction_revision: 0,
                    expected_decision_number: 0, expected_revision_token: token }.to_json
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("shift", "kiosk_unsaved_actions")).to eq(expected)
        token = response.parsed_body.dig("shift", "source_revision", "revision_token")

        post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections", headers: reviewer_headers(reviewer),
          params: { action_key: "correct-1", corrected_clocked_in_at: guam.parse("2026-12-07 07:00").iso8601,
                    corrected_clocked_out_at: guam.parse("2026-12-07 08:30").iso8601, corrected_paid_break_seconds: 0,
                    corrected_unpaid_break_seconds: 0, reason: "Left later.", expected_correction_revision: 0,
                    expected_decision_number: 1, expected_revision_token: token }.to_json
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("shift", "kiosk_unsaved_actions")).to eq(expected)
      end
    end

    it "is never returned for a shift outside the reviewer's groups" do
      reviewer = reviewer!
      other = create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz")
      assign!(other)
      other_pin = assign_pin!(other)
      at("2026-12-07 07:00") do
        sign_in!(pin: other_pin)
        expect(kiosk_post("clock/in", { action_key: "other-in" })).to have_http_status(:created)
        intent!("other-lost", "clock_out")
        expect(kiosk_post("actions/other-lost/cancel", { reason: "closed_mid_count" })).to have_http_status(:accepted)
      end
      shift_id = in_company { TimekeepingShift.sole.id }
      at("2026-12-07 12:00") do
        get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: reviewer_headers(reviewer)
        expect(response).to have_http_status(:forbidden)
        expect(response.body).not_to include("kiosk_unsaved_actions")
        get "/api/v1/admin/timekeeping_reviews", headers: reviewer_headers(reviewer)
        expect(response.parsed_body["shifts"].map { |shift| shift["id"].to_s }).not_to include(shift_id.to_s)
      end
    end
  end
end
