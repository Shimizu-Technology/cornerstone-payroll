# frozen_string_literal: true

require "rails_helper"

# p1.08 B4a session extension (spec 7.1, 8.1 M5, 8.5, 11.3 B4a, 12 #11).
# The close-after-commit proof for a failed extend, and the lock-order race
# with a credential disable, run without a test transaction in
# spec/services/timekeeping/kiosk_concurrency_spec.rb.
RSpec.describe "Kiosk session extension", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Kiosk Extend Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-extend-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-extend-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_kiosk_extend_admin") }
  let(:employee) { create(:employee, company: company, department: nil, first_name: "Luis", last_name: "Reyes") }
  let(:auth) { ->(_locked) { admin } }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "luis.extend@demo-clock.example"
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

    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      assignments = Timekeeping::Assignments.new
      @site = assignments.create_site!(company: company, params: { name: "Tamuning Clinic", code: "TAM" }, authorize: auth)[:id]
      @other_site = assignments.create_site!(company: company, params: { name: "Dededo Clinic", code: "DED" }, authorize: auth)[:id]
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

  def at(local, &block)
    travel_to(guam.parse(local), with_usec: true, &block)
  end

  def sign_in!
    post "/api/v1/kiosk/sessions", params: { pin: @pin }.to_json,
      headers: { "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => @device[:token] }
    expect(response).to have_http_status(:created), response.body
    response.parsed_body
  end

  def extend!(token)
    post "/api/v1/kiosk/sessions/extend", headers: {
      "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => @device[:token], "X-Kiosk-Session-Token" => token
    }
    response
  end

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def session_row
    in_company { TimekeepingKioskSession.where(company_id: company.id).order(:id).last }
  end

  def guam_iso(local)
    guam.parse(local).iso8601(3)
  end

  it "extends to now + 2 minutes more than ten times, and never past 15 minutes from sign-in" do
    signed_in = sign_in!
    token = signed_in.fetch("session_token")
    expect(signed_in.fetch("session_max_expires_at")).to eq(guam_iso("2026-12-04 09:15:00"))

    # A "Still here?" every 65 seconds: eleven full extensions, a twelfth that
    # reaches the cap, and a thirteenth refused at it.
    (1..12).each do |cycle|
      now = guam.local(2026, 12, 4, 9) + (65 * cycle)
      travel_to(now) do
        expect(extend!(token)).to have_http_status(:ok), response.body
        expected = [ now + 2.minutes, guam.local(2026, 12, 4, 9, 15) ].min
        expect(response.parsed_body).to eq(
          "expires_at" => expected.iso8601(3),
          "server_now" => now.iso8601(3),
          "ttl_seconds" => (expected - now).floor,
          "session_max_expires_at" => guam_iso("2026-12-04 09:15:00")
        )
        expect(session_row.expires_at).to eq(expected)
      end
    end

    at("2026-12-04 09:14:05") do
      expect(extend!(token)).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "session_extension_limit",
        "session_max_expires_at" => guam_iso("2026-12-04 09:15:00"))
      expect(session_row).to have_attributes(status: "active", expires_at: guam.local(2026, 12, 4, 9, 15))
    end

    # At the cap the session ends like any other, and is never revived.
    at("2026-12-04 09:15:00") do
      expect(extend!(token)).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("kiosk_session_expired")
    end
    expect(session_row).to have_attributes(status: "expired", ended_reason: "extend_revalidation_failed", session_token_digest: nil)
    in_company do
      expect(AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#session_started").count).to eq(1)
      expect(AuditLog.where(company_id: company.id).where("action LIKE ?", "%extend%")).to be_empty
    end
  end

  it "answers a repeat at the same instant, and a small step back, with the stored expiry before the cap" do
    token = sign_in!.fetch("session_token")
    at("2026-12-04 09:00:30") do
      expect(extend!(token)).to have_http_status(:ok), response.body
      stored = session_row.expires_at
      expect(stored).to eq(guam.local(2026, 12, 4, 9, 2, 30))

      expect(extend!(token)).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("expires_at" => guam_iso("2026-12-04 09:02:30"), "ttl_seconds" => 120,
        "session_max_expires_at" => guam_iso("2026-12-04 09:15:00"))
      expect(session_row.expires_at).to eq(stored)
    end

    # The clock stepped back a little: the expiry only moves forward, so it stays.
    at("2026-12-04 09:00:20") do
      expect(extend!(token)).to have_http_status(:ok), response.body
      expect(response.parsed_body).to include("expires_at" => guam_iso("2026-12-04 09:02:30"))
      expect(session_row.expires_at).to eq(guam.local(2026, 12, 4, 9, 2, 30))
    end
  end

  it "caps the extension at the tablet's own expiry" do
    in_company { TimekeepingKioskDevice.find(@device[:id]).update!(expires_at: guam.local(2026, 12, 4, 9, 3)) }
    token = sign_in!.fetch("session_token")
    at("2026-12-04 09:01:30") do
      expect(extend!(token)).to have_http_status(:ok)
      expect(response.parsed_body).to include("expires_at" => guam_iso("2026-12-04 09:03:00"),
        "session_max_expires_at" => guam_iso("2026-12-04 09:03:00"))
    end
    at("2026-12-04 09:02:30") do
      expect(extend!(token)).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("session_extension_limit")
    end
  end

  it "refuses an expired session and closes it as expired" do
    token = sign_in!.fetch("session_token")
    at("2026-12-04 09:02:00") do
      expect(extend!(token)).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("kiosk_session_expired")
    end
    expect(session_row).to have_attributes(status: "expired", ended_reason: "extend_revalidation_failed")
    at("2026-12-04 09:02:01") do
      expect(extend!(token)).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("kiosk_session_unauthorized")
    end
  end

  {
    "a terminated worker" => [ :forbidden, "worker_ineligible" ],
    "a disabled credential" => [ :forbidden, "worker_ineligible" ],
    "an archived site" => [ :forbidden, "site_archived" ],
    "a removed site assignment" => [ :forbidden, "site_access_denied" ]
  }.each do |label, (status, code)|
    it "returns the punch's error for #{label} and closes the session as revoked" do
      token = sign_in!.fetch("session_token")
      in_company do
        case label
        when "a terminated worker"
          employee.update_columns(termination_date: Date.new(2026, 12, 4))
        when "a disabled credential"
          TimekeepingKioskWorkerCredential.find_by!(employee_id: employee.id)
            .update!(status: "disabled", disabled_at: Time.current, disabled_by_user: admin)
        when "an archived site"
          # archive_site! refuses sites with active kiosks; set archived directly to test defense-in-depth on session extend.
          TimekeepingSite.find(@site).update!(status: "archived", archived_at: Time.current, archived_by_user: admin)
        when "a removed site assignment"
          Timekeeping::Assignments.new.assign_worker!(company: company, employee_id: employee.id,
            params: { site_ids: [ @other_site ], primary_site_id: @other_site }, authorize: auth)
        end
      end
      expect(session_row.status).to eq("active")

      at("2026-12-04 09:01:00") do
        expect(extend!(token)).to have_http_status(status)
        expect(response.parsed_body["code"]).to eq(code)
      end
      expect(session_row).to have_attributes(status: "revoked", ended_reason: "extend_revalidation_failed",
        session_token_digest: nil, ended_at: be_present)
      expect(session_row.expires_at).to eq(guam.local(2026, 12, 4, 9, 2))
    end
  end

  it "keeps a device failure on its usual path" do
    token = sign_in!.fetch("session_token")
    post "/api/v1/admin/timekeeping_kiosks/#{@device[:id]}/revoke", params: {}.to_json, headers: admin_headers
    expect(response).to have_http_status(:ok)
    expect(extend!(token)).to have_http_status(:unauthorized)
    expect(response.parsed_body["code"]).to eq("kiosk_device_unauthorized")
    expect(session_row).to have_attributes(status: "revoked", ended_reason: "device_revoked")
  end

  it "needs a session token and refuses client-supplied identifiers" do
    expect(extend!("")).to have_http_status(:unauthorized)
    expect(response.parsed_body["code"]).to eq("kiosk_session_unauthorized")

    token = sign_in!.fetch("session_token")
    post "/api/v1/kiosk/sessions/extend", params: { kiosk_session_id: session_row.id }.to_json, headers: {
      "CONTENT_TYPE" => "application/json", "X-Kiosk-Device-Token" => @device[:token], "X-Kiosk-Session-Token" => token
    }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("forbidden_kiosk_identifiers")
  end

  describe "the session trigger and check (M5)" do
    # Each statement in its own savepoint, so a refused one leaves the test usable.
    def update_expiry!(session, expires_at, **attributes)
      in_company do
        ApplicationRecord.transaction(requires_new: true) do
          TimekeepingKioskSession.where(id: session.id).update_all(attributes.merge(expires_at: expires_at))
        end
      end
    end

    it "lets expiry move only forward, up to 15 minutes, on an active session" do
      sign_in!
      session = session_row
      expect { update_expiry!(session, session.expires_at - 1.second) }
        .to raise_error(ActiveRecord::StatementInvalid, /can only move forward, up to 15 minutes/)
      expect { update_expiry!(session, session.started_at + 15.minutes + 1.second) }
        .to raise_error(ActiveRecord::StatementInvalid, /can only move forward, up to 15 minutes/)
      expect { update_expiry!(session, session.started_at + 15.minutes) }.not_to raise_error

      # Closing changes only status and ended_at; a close that moves expiry is refused.
      expect do
        update_expiry!(session, session.started_at + 14.minutes, status: "ended", session_token_digest: nil, ended_at: Time.current)
      end.to raise_error(ActiveRecord::StatementInvalid, /can only move forward/)
    end

    it "refuses any change to a closed session's expiry" do
      sign_in!
      session = session_row
      in_company { session.update!(status: "ended", session_token_digest: nil, ended_at: Time.current, ended_reason: "worker_done") }
      expect { update_expiry!(session, session.expires_at + 1.minute) }
        .to raise_error(ActiveRecord::StatementInvalid, /Closed timekeeping kiosk sessions cannot be modified/)
    end

    it "never reads the wall clock, so an extension dated in the past still passes" do
      at("2019-03-01 08:00:00") do
        in_company { TimekeepingKioskDevice.find(@device[:id]).update!(expires_at: guam.local(2026, 12, 31)) }
      end
      token = at("2019-03-01 08:00:00") { sign_in!.fetch("session_token") }
      at("2019-03-01 08:01:00") do
        expect(extend!(token)).to have_http_status(:ok), response.body
        expect(response.parsed_body["expires_at"]).to eq(guam_iso("2019-03-01 08:03:00"))
      end
    end

    it "holds the 15-minute window check on insert, and the model refuses it first" do
      sign_in!
      session = session_row
      attributes = session.attributes.except("id").merge(
        "status" => "ended", "session_token_digest" => nil, "ended_at" => Time.current, "ended_reason" => "worker_done",
        "expires_at" => session.started_at + 16.minutes
      )
      expect { in_company { ApplicationRecord.transaction(requires_new: true) { TimekeepingKioskSession.insert_all!([ attributes ]) } } }
        .to raise_error(ActiveRecord::StatementInvalid, /tk_kiosk_sessions_expiry_window_check/)

      session.expires_at = session.started_at + 16.minutes
      expect(session).not_to be_valid
      expect(session.errors[:expires_at]).to include("must be within 15 minutes of started_at")
    end
  end
end
