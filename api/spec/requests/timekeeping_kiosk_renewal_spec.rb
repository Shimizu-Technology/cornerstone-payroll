# frozen_string_literal: true

require "rails_helper"

# p1.08 B4a admin renew and renewal reminders (spec 8.1 M6, 8.8, 11.3 B4a).
RSpec.describe "Kiosk renewal", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Kiosk Renewal Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-renewal-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-renewal-demo" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_kiosk_renew_admin") }
  let(:viewer_user) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_kiosk_renew_viewer") }
  let(:auth) { ->(_locked) { admin } }
  let(:paired_at) { guam.local(2026, 12, 4, 9) }

  around do |example|
    travel_to(paired_at)
    example.run
  ensure
    travel_back
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!

    in_company do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      assignments = Timekeeping::Assignments.new
      @site = assignments.create_site!(company: company, params: { name: "Tamuning Clinic", code: "TAM" }, authorize: auth)[:id]
      PortalNotificationRecipient.create!(company: company, user: admin)
      PortalNotificationRecipient.create!(company: company, user: viewer_user)
    end
    @device = pair_kiosk!("Counter Tablet")
  end

  def in_company(&block)
    TenantScope.with_company(company.id, &block)
  end

  def admin_headers(user = admin)
    bearer(user.clerk_id).merge("X-Company-Id" => company.id.to_s, "CONTENT_TYPE" => "application/json")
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

  def renew!(device_id = @device[:id], user: admin)
    post "/api/v1/admin/timekeeping_kiosks/#{device_id}/renew", params: {}.to_json, headers: admin_headers(user)
    response
  end

  def update_settings!(payload = {}, user: admin, company_id: company.id, **fields)
    headers = bearer(user.clerk_id).merge("X-Company-Id" => company_id.to_s, "CONTENT_TYPE" => "application/json")
    put "/api/v1/admin/timekeeping_kiosks/settings", params: payload.merge(fields).to_json, headers: headers
    response
  end

  def device_row(id = @device[:id])
    in_company { TimekeepingKioskDevice.find(id) }
  end

  def expect_refused(reason)
    expect(response).to have_http_status(:unprocessable_entity), response.body
    expect(response.parsed_body).to include("code" => "renew_not_allowed", "reason" => reason)
  end

  def renewal_events
    in_company do
      PortalNotificationEvent.where(company_id: company.id, event_type: "timekeeping_kiosk_renewal_due").order(:id).to_a
    end
  end

  describe "configurable pairing_duration_days (p1.17)" do
    it "defaults to 90 days on workspace read and newly paired tablets with a 1-year token-rotation ceiling" do
      expect(device_row.expires_at).to eq(paired_at + 90.days)

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("settings", "pairing_duration_days")).to eq(90)
      serialized_device = response.parsed_body["devices"].find { |d| d["id"] == @device[:id] }
      expect(serialized_device).to include(
        "expires_at" => (paired_at + 90.days).utc.iso8601,
        "renew_limit_at" => (paired_at + 365.days).utc.iso8601,
        "renewable" => true
      )
    end

    it "supports all 4 valid durations (30, 90, 180, 365) via PUT, audits before/after, and leaves existing tablets unchanged until renewed" do
      original_expiry = device_row.expires_at
      expect(original_expiry).to eq(paired_at + 90.days)

      [
        [ 30, 90 ],
        [ 180, 30 ],
        [ 365, 180 ],
        [ 90, 365 ]
      ].each do |target_days, expected_from|
        expect(update_settings!(pairing_duration_days: target_days)).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("settings", "pairing_duration_days")).to eq(target_days)

        audit = in_company { AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#settings_updated").order(:id).last }
        expect(audit.metadata).to include(
          "pairing_duration_days_from" => expected_from,
          "pairing_duration_days_to" => target_days
        )

        # Newly paired tablet uses the configured duration.
        fresh = pair_kiosk!("Tablet #{target_days}d")
        expect(device_row(fresh[:id]).expires_at).to eq(paired_at + target_days.days)
      end

      # Existing tablet paired before settings changed kept its original expires_at.
      expect(device_row.expires_at).to eq(original_expiry)
    end

    it "rejects invalid and infinite durations (0, -1, nil, 999, non-integers) and enforces the DB check constraint" do
      [ 0, -1, nil, 999, 60, "90", "never", true ].each do |invalid_value|
        update_settings!(pairing_duration_days: invalid_value)
        expect(response).to have_http_status(:unprocessable_entity), "expected 422 for #{invalid_value.inspect}, got #{response.status}"
        expect(response.parsed_body["code"]).to eq("invalid_pairing_duration")
      end

      # Omitting pairing_duration_days keeps the current setting intact.
      expect(update_settings!(pairing_duration_days: 180)).to have_http_status(:ok)
      expect(update_settings!(break_types: [ "paid_rest" ])).to have_http_status(:ok)
      expect(response.parsed_body.dig("settings", "pairing_duration_days")).to eq(180)

      # DB check constraint rejects out-of-set values even when validations are bypassed.
      in_company do
        setting = TimekeepingKioskSetting.find_by!(company_id: company.id)
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            setting.update_columns(pairing_duration_days: 0)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /tk_kiosk_settings_pairing_duration_days_check/)
      end
    end

    it "carries over expires_at unchanged when moving a paired kiosk to another site" do
      second_site = in_company do
        Timekeeping::Assignments.new.create_site!(company: company, params: { name: "Hagatna Annex", code: "HAG" }, authorize: auth)[:id]
      end
      expect(update_settings!(pairing_duration_days: 365)).to have_http_status(:ok)
      original_expiry = device_row.expires_at

      travel_to(paired_at + 10.days) do
        patch "/api/v1/admin/timekeeping_kiosks/devices/#{@device[:id]}/site",
          params: { site_id: second_site }.to_json,
          headers: admin_headers
        expect(response).to have_http_status(:ok), response.body
        moved_id = response.parsed_body.dig("device", "id")
        expect(device_row(moved_id).expires_at).to eq(original_expiry)
      end
    end

    it "stays off-by-default for real (non-demo) organizations" do
      real_company = create(:company, organization: organization, name: "Real Client Co", payroll_environment: "live", demo: false)
      real_admin = create(:user, role: :super_admin, organization: organization, company: real_company, clerk_id: "user_real_kiosk_admin")

      update_settings!({ pairing_duration_days: 180 }, user: real_admin, company_id: real_company.id)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
    end
  end

  it "answers a break-type sync refusal with a 422, not a server error" do
    allow(Timekeeping::BreakTypes).to receive(:sync_kinds!)
      .and_raise(Timekeeping::BreakTypes::Error.new("duplicate_break_type", "Each break needs its own name."))
    update_settings!(break_types: %w[paid_rest unpaid_meal])
    expect(response).to have_http_status(:unprocessable_entity), response.body
    expect(response.parsed_body).to include("code" => "duplicate_break_type")
    in_company { expect(TimekeepingKioskSetting.find_by(company_id: company.id)&.break_types).not_to eq(%w[paid_rest unpaid_meal]) }
  end

  it "advances the shared policy version when it changes custom break types, so a stale break editor gets a 409" do
    in_company do
      Timekeeping::BreakTypes.save!(company: company, expected_version: 1, authorize: auth,
        break_types: [ { name: "Coffee", kind: "paid_rest", expected_minutes: 10, minimum_unpaid_minutes: nil } ])
    end
    expect(update_settings!(break_types: %w[paid_rest unpaid_meal])).to have_http_status(:ok), response.body
    in_company do
      expect(TimekeepingPolicySetting.find_by!(company_id: company.id).version).to eq(3)
      expect(TimekeepingBreakType.where(company_id: company.id).active.pluck(:name)).to contain_exactly("Coffee", "Lunch")
      expect {
        Timekeeping::BreakTypes.save!(company: company, expected_version: 2, authorize: auth,
          break_types: [ { name: "Coffee", kind: "paid_rest", expected_minutes: 10, minimum_unpaid_minutes: nil } ])
      }.to raise_error(Timekeeping::PolicySettings::Error) { |error| expect(error.code).to eq("policy_settings_conflict") }
      expect(TimekeepingBreakType.where(company_id: company.id).active.pluck(:name)).to contain_exactly("Coffee", "Lunch")
    end

    # A kiosk save that leaves the custom types as they are keeps the version.
    expect(update_settings!(break_types: %w[paid_rest unpaid_meal])).to have_http_status(:ok), response.body
    in_company { expect(TimekeepingPolicySetting.find_by!(company_id: company.id).version).to eq(3) }
  end

  it "refuses a kiosk break list that would offer an 11th active type" do
    in_company do
      Timekeeping::BreakTypes.save!(company: company, expected_version: 1, authorize: auth,
        break_types: (1..10).map { |n| { name: "Rest #{n}", kind: "paid_rest", expected_minutes: 10, minimum_unpaid_minutes: nil } })
    end
    update_settings!(break_types: %w[paid_rest unpaid_meal])
    expect(response).to have_http_status(:unprocessable_entity), response.body
    expect(response.parsed_body["code"]).to eq("invalid_break_types")
    in_company do
      expect(TimekeepingBreakType.where(company_id: company.id).active.count).to eq(10)
      expect(TimekeepingKioskSetting.find_by(company_id: company.id).break_types).to eq(%w[paid_rest])
      expect(TimekeepingPolicySetting.find_by!(company_id: company.id).version).to eq(2)
    end
  end

  describe "POST renew" do
    it "extends 30d/90d/180d setups up to the 1-year token-rotation ceiling, clears reminders, audits, and refuses past 1 year" do
      expect(device_row.expires_at).to eq(paired_at + 90.days)
      in_company do
        device_row.update!(renewal_7d_reminded_at: paired_at + 83.days, renewal_1d_reminded_at: paired_at + 89.days)
      end

      # Default 90 days: renewing at day 85 extends to day 175.
      travel_to(paired_at + 85.days) do
        expect(renew!).to have_http_status(:ok), response.body
        expect(response.parsed_body["extended"]).to be(true)
        expect(response.parsed_body["device"]).to include(
          "expires_at" => (paired_at + 175.days).utc.iso8601,
          "renew_limit_at" => (paired_at + 365.days).utc.iso8601,
          "renewable" => true
        )
      end
      expect(device_row).to have_attributes(
        expires_at: paired_at + 175.days,
        renewal_7d_reminded_at: nil,
        renewal_1d_reminded_at: nil
      )
      audit = in_company { AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#device_renewed").sole }
      expect(audit.metadata).to include(
        "kiosk_device_id" => @device[:id].to_i,
        "pairing_duration_days" => 90,
        "previous_expires_at" => (paired_at + 90.days).utc.iso8601,
        "expires_at" => (paired_at + 175.days).utc.iso8601
      )

      # Switching to 180 days and renewing at day 170 extends to day 350.
      expect(update_settings!(pairing_duration_days: 180)).to have_http_status(:ok)
      travel_to(paired_at + 170.days) do
        expect(renew!).to have_http_status(:ok)
        expect(response.parsed_body["extended"]).to be(true)
      end
      expect(device_row.expires_at).to eq(paired_at + 350.days)

      # Switching to 30 days and renewing at day 345 caps cleanly at paired_at + 365 days.
      expect(update_settings!(pairing_duration_days: 30)).to have_http_status(:ok)
      travel_to(paired_at + 345.days) do
        expect(renew!).to have_http_status(:ok)
        expect(response.parsed_body["extended"]).to be(true)
        expect(response.parsed_body["device"]).to include(
          "expires_at" => (paired_at + 365.days).utc.iso8601,
          "renew_limit_at" => (paired_at + 365.days).utc.iso8601,
          "renewable" => false
        )
      end
      expect(device_row.expires_at).to eq(paired_at + 365.days)

      # Once at the 1-year ceiling, renewing again is refused with pairing_age_limit.
      travel_to(paired_at + 360.days) { renew! }
      expect_refused("pairing_age_limit")
      expect(response.parsed_body["error"]).to include("1-year limit")

      # Once expired at day 365, renew is refused with expired.
      travel_to(paired_at + 365.days) { renew! }
      expect_refused("expired")
    end

    it "marks a 365-day setup as non-renewable once paired and refuses renew with pairing_age_limit" do
      expect(update_settings!(pairing_duration_days: 365)).to have_http_status(:ok)
      annual = pair_kiosk!("Annual Tablet")

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response).to have_http_status(:ok)
      serialized = response.parsed_body["devices"].find { |d| d["id"] == annual[:id] }
      expect(serialized).to include(
        "expires_at" => (paired_at + 365.days).utc.iso8601,
        "renew_limit_at" => (paired_at + 365.days).utc.iso8601,
        "renewable" => false
      )

      travel_to(paired_at + 358.days) { renew!(annual[:id]) }
      expect_refused("pairing_age_limit")
      expect(response.parsed_body["error"]).to include("1-year limit")
    end

    it "returns extended: false without auditing when renew would not extend an existing expiry (same instant or lowered setting)" do
      # Same instant as pairing (short of the 1-year limit).
      expect(renew!).to have_http_status(:ok), response.body
      expect(response.parsed_body["extended"]).to be(false)
      expect(response.parsed_body["device"]).to include(
        "expires_at" => (paired_at + 90.days).utc.iso8601,
        "renew_limit_at" => (paired_at + 365.days).utc.iso8601,
        "renewable" => true
      )
      expect(device_row.expires_at).to eq(paired_at + 90.days)
      expect(in_company { AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#device_renewed").count }).to eq(0)

      # Pair under 180d, lower company setting to 30d, click Renew at day 10 -> no-op with extended: false.
      expect(update_settings!(pairing_duration_days: 180)).to have_http_status(:ok)
      semi_annual = pair_kiosk!("Semi-Annual Tablet")
      expect(update_settings!(pairing_duration_days: 30)).to have_http_status(:ok)

      travel_to(paired_at + 10.days) do
        expect(renew!(semi_annual[:id])).to have_http_status(:ok), response.body
        expect(response.parsed_body["extended"]).to be(false)
        expect(response.parsed_body.dig("device", "expires_at")).to eq((paired_at + 180.days).utc.iso8601)
      end
      expect(device_row(semi_annual[:id]).expires_at).to eq(paired_at + 180.days)
      expect(in_company { AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#device_renewed").count }).to eq(0)
    end

    it "refuses revoked, pending, re-pair-required, expired and archived-site tablets" do
      travel_to(paired_at + 91.days) { renew! }
      expect_refused("expired")

      post "/api/v1/admin/timekeeping_kiosks", params: { site_id: @site, name: "Pending" }.to_json, headers: admin_headers
      renew!(response.parsed_body.dig("device", "id"))
      expect_refused("pending")

      revoked = pair_kiosk!("Revoked")
      post "/api/v1/admin/timekeeping_kiosks/#{revoked[:id]}/revoke", params: {}.to_json, headers: admin_headers
      renew!(revoked[:id])
      expect_refused("revoked")

      # archive_site! refuses sites with active kiosks; set archived directly to test defense-in-depth on renew.
      in_company { TimekeepingSite.find(@site).update!(status: "archived", archived_at: Time.current, archived_by_user: admin) }
      renew!
      expect_refused("site_archived")
      expect(device_row.expires_at).to eq(paired_at + 90.days)
    end

    it "is refused while the module is off, and for a tablet paired under an earlier activation" do
      in_company do
        open = CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::Kiosk::SWITCH_KEY)
        ModuleSwitch.turn_off!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: open.id, reason: "Pause kiosk")
      end
      renew!
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
      in_company do
        latest = CompanyModuleSwitch.where(company: company, key: Timekeeping::Kiosk::SWITCH_KEY).order(:id).last
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: latest.id)
      end
      renew!
      expect_refused("re_pair_required")
    end

    it "is refused for staff who can't manage kiosks and for a tablet that isn't the company's" do
      renew!(user: viewer_user)
      expect(response).to have_http_status(:forbidden)
      renew!(999_999)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("device_not_found")
      expect(device_row.expires_at).to eq(paired_at + 90.days)
    end
  end

  describe TimekeepingKioskRenewalReminderJob do
    it "runs with no tenant scope and emails the kiosk admins once at 7 days and once at 1 day" do
      expect(TenantScope.current).to be_nil
      travel_to(paired_at + 82.days + 23.hours) { described_class.perform_now }
      expect(renewal_events).to be_empty
      expect(device_row.renewal_7d_reminded_at).to be_nil

      travel_to(paired_at + 83.days) { described_class.perform_now }
      seven_day = renewal_events.sole
      expect(seven_day.metadata).to include("window" => "7d", "kiosk_device_id" => @device[:id].to_i,
        "device_name" => "Counter Tablet", "site_name" => "Tamuning Clinic", "renewable" => true)
      expect(device_row.renewal_7d_reminded_at).to eq(paired_at + 83.days)
      expect(device_row.renewal_1d_reminded_at).to be_nil
      # Kiosk admins only: listed staff who can manage the company's kiosks.
      expect(in_company { seven_day.deliveries.pluck(:user_id) }).to eq([ admin.id ])
      email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "immediate", events: [ seven_day ])
      expect(email.lines).to include("Counter Tablet at Tamuning Clinic: setup ends in 7 days.")
      expect(email.lines.join(" ")).to include("Renew it in Site kiosks")
      expect(email.link).to end_with("/companies/#{company.id}/timekeeping-kiosks")

      # Hourly runs skip a device whose column is set.
      travel_to(paired_at + 83.days + 1.hour) { described_class.perform_now }
      travel_to(paired_at + 88.days + 23.hours) { described_class.perform_now }
      expect(renewal_events.size).to eq(1)

      travel_to(paired_at + 89.days) { described_class.perform_now }
      expect(renewal_events.size).to eq(2)
      expect(renewal_events.last.metadata["window"]).to eq("1d")
      expect(device_row.renewal_1d_reminded_at).to eq(paired_at + 89.days)
      email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "immediate", events: [ renewal_events.last ])
      expect(email.lines).to include("Counter Tablet at Tamuning Clinic: setup ends in 1 day.")

      travel_to(paired_at + 89.days + 2.hours) { described_class.perform_now }
      expect(renewal_events.size).to eq(2)

      # Renew clears both, so the new expiry gets its own two reminders.
      travel_to(paired_at + 89.days + 3.hours) { expect(renew!).to have_http_status(:ok) }
      expect(device_row).to have_attributes(renewal_7d_reminded_at: nil, renewal_1d_reminded_at: nil)
      new_expiry = device_row.expires_at
      travel_to(new_expiry - 7.days) { described_class.perform_now }
      expect(renewal_events.size).to eq(3)
      expect(renewal_events.last.metadata).to include("window" => "7d", "expires_at" => new_expiry.utc.iso8601)
    end

    it "fires 7d and 1d reminders cleanly for 30-day, 180-day, and 365-day setups (marking 365d as re-pair required)" do
      [ [ 30, true ], [ 180, true ], [ 365, false ] ].each do |days, expected_renewable|
        expect(update_settings!(pairing_duration_days: days)).to have_http_status(:ok)
        kiosk = pair_kiosk!("Tablet #{days}d")
        expiry = paired_at + days.days

        travel_to(expiry - 7.days) { described_class.perform_now }
        device_events = renewal_events.select { |e| e.metadata["kiosk_device_id"] == kiosk[:id].to_i }
        expect(device_events.map { |e| [ e.metadata["window"], e.metadata["renewable"] ] }).to eq([ [ "7d", expected_renewable ] ])

        email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "immediate", events: [ device_events.first ])
        if expected_renewable
          expect(email.lines.join(" ")).to include("Renew it in Site kiosks")
        else
          expect(email.lines.join(" ")).to include("It has reached its 1-year limit and can't be renewed.")
          expect(email.lines.join(" ")).to include("Set it up again in Site kiosks with a new code")
          expect(email.lines.join(" ")).not_to include("Renew it")
        end

        travel_to(expiry - 1.day) { described_class.perform_now }
        device_events = renewal_events.select { |e| e.metadata["kiosk_device_id"] == kiosk[:id].to_i }
        expect(device_events.map { |e| e.metadata["window"] }).to eq(%w[7d 1d])
      end
    end

    it "sends only the 1-day email to a device first seen inside a day, and skips tablets that can't be renewed" do
      second = pair_kiosk!("Annex Tablet")
      revoked = pair_kiosk!("Revoked Tablet")
      post "/api/v1/admin/timekeeping_kiosks/#{revoked[:id]}/revoke", params: {}.to_json, headers: admin_headers

      travel_to(paired_at + 89.days + 12.hours) { described_class.perform_now }
      windows = renewal_events.map { |event| event.metadata.values_at("kiosk_device_id", "window") }
      expect(windows).to contain_exactly([ @device[:id].to_i, "1d" ], [ second[:id].to_i, "1d" ])
      expect(device_row).to have_attributes(renewal_7d_reminded_at: be_present, renewal_1d_reminded_at: be_present)
      expect(device_row(revoked[:id])).to have_attributes(renewal_7d_reminded_at: nil, renewal_1d_reminded_at: nil)

      # Expired tablets aren't reminded either.
      travel_to(paired_at + 91.days) { described_class.perform_now }
      expect(renewal_events.size).to eq(2)
    end

    it "skips a tablet at an archived site" do
      # archive_site! refuses sites with active kiosks; set archived directly to test defense-in-depth on renew.
      in_company { TimekeepingSite.find(@site).update!(status: "archived", archived_at: Time.current, archived_by_user: admin) }
      travel_to(paired_at + 83.days) { described_class.perform_now }
      expect(renewal_events).to be_empty
      expect(device_row.renewal_7d_reminded_at).to be_nil
    end

    it "marks a renewable tablet's reminder as renewable, with the renew copy" do
      travel_to(paired_at + 83.days) { described_class.perform_now }
      event = renewal_events.sole
      expect(event.metadata).to include("renewable" => true)
      email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "immediate", events: [ event ])
      expect(email.lines.join(" ")).to include("Renew it in Site kiosks")
    end

    {
      "an inactive company" => ->(spec) { spec.company.update_columns(active: false) },
      "an inactive organization" => ->(spec) { spec.organization.update_columns(status: "suspended") },
      "a practice copy" => ->(spec) { allow_any_instance_of(Company).to receive(:practice_copy?).and_return(true) }
    }.each do |label, disable|
      it "sends nothing and writes no reminded-at for #{label}" do
        instance_exec(self, &disable)
        travel_to(paired_at + 83.days) { described_class.perform_now }
        expect(renewal_events).to be_empty
        expect(device_row).to have_attributes(renewal_7d_reminded_at: nil, renewal_1d_reminded_at: nil)
      end
    end

    it "reminds a real (non-demo) company's tablets too, once its Phone clock is on" do
      # The switch row carries go-live readiness results (demo setup records them), so it counts for a real company.
      allow_any_instance_of(Company).to receive(:demo?).and_return(false)
      travel_to(paired_at + 83.days) { described_class.perform_now }
      expect(renewal_events.sole.metadata).to include("window" => "7d")
      expect(device_row.renewal_7d_reminded_at).to be_present
    end

    it "is scheduled hourly in production" do
      recurring = YAML.load_file(Rails.root.join("config/recurring.yml")).fetch("production")
      expect(recurring.fetch("remind_timekeeping_kiosk_renewals")).to include(
        "class" => "TimekeepingKioskRenewalReminderJob", "schedule" => "every hour at minute 20"
      )
    end
  end
end
