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

  def update_settings!(payload, method: :put, user: admin, company_id: company.id)
    headers = bearer(user.clerk_id).merge("X-Company-Id" => company_id.to_s, "CONTENT_TYPE" => "application/json")
    public_send(method, "/api/v1/admin/timekeeping_kiosks/settings", params: payload.to_json, headers: headers)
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
    it "defaults to 90 days on workspace read and newly paired tablets" do
      expect(device_row.expires_at).to eq(paired_at + 90.days)

      get "/api/v1/admin/timekeeping_kiosks", headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("settings", "pairing_duration_days")).to eq(90)
      serialized_device = response.parsed_body["devices"].find { |d| d["id"] == @device[:id] }
      expect(serialized_device).to include(
        "expires_at" => (paired_at + 90.days).utc.iso8601,
        "renew_limit_at" => nil
      )
    end

    it "supports all 4 valid durations (30, 90, 180, 365) via PUT/PATCH, audits before/after, and leaves existing tablets unchanged until renewed" do
      original_expiry = device_row.expires_at
      expect(original_expiry).to eq(paired_at + 90.days)

      # Update to 30, 180, 365, and back to 90 (exercising both PUT and PATCH).
      [
        [ :patch, 30, 90 ],
        [ :put, 180, 30 ],
        [ :patch, 365, 180 ],
        [ :put, 90, 365 ]
      ].each do |http_method, target_days, expected_from|
        expect(update_settings!({ pairing_duration_days: target_days }, method: http_method)).to have_http_status(:ok), response.body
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
        update_settings!({ pairing_duration_days: invalid_value }, method: :patch)
        expect(response).to have_http_status(:unprocessable_entity), "expected 422 for #{invalid_value.inspect}, got #{response.status}"
        expect(response.parsed_body["code"]).to eq("invalid_pairing_duration")
      end

      # Omitting pairing_duration_days keeps the current setting intact.
      expect(update_settings!({ pairing_duration_days: 180 })).to have_http_status(:ok)
      expect(update_settings!({ break_types: [ "paid_rest" ] })).to have_http_status(:ok)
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
      expect(update_settings!({ pairing_duration_days: 365 })).to have_http_status(:ok)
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

      update_settings!({ pairing_duration_days: 180 }, method: :patch, user: real_admin, company_id: real_company.id)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")
    end
  end

  describe "POST renew" do
    it "moves the expiry to now + configured pairing_duration_days across all 4 durations, clears both reminders, and audits" do
      expect(device_row.expires_at).to eq(paired_at + 90.days)
      in_company do
        device_row.update!(renewal_7d_reminded_at: paired_at + 83.days, renewal_1d_reminded_at: paired_at + 89.days)
      end

      # Default 90 days: renewing at day 85 extends to day 175 (no 90-day wall).
      travel_to(paired_at + 85.days) do
        expect(renew!).to have_http_status(:ok), response.body
        expect(response.parsed_body["device"]).to include(
          "expires_at" => (paired_at + 175.days).utc.iso8601,
          "renew_limit_at" => nil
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

      # Switching to 365 days and renewing at day 170 extends to day 535.
      expect(update_settings!({ pairing_duration_days: 365 })).to have_http_status(:ok)
      travel_to(paired_at + 170.days) { expect(renew!).to have_http_status(:ok) }
      expect(device_row.expires_at).to eq(paired_at + 535.days)

      # Lowering duration to 30 days never shortens an existing tablet's expiry on early renew.
      expect(update_settings!({ pairing_duration_days: 30 })).to have_http_status(:ok)
      travel_to(paired_at + 200.days) { expect(renew!).to have_http_status(:ok) }
      expect(device_row.expires_at).to eq(paired_at + 535.days)

      # Once within 30 days of expiry, renewing extends by the configured 30 days.
      travel_to(paired_at + 530.days) { expect(renew!).to have_http_status(:ok) }
      expect(device_row.expires_at).to eq(paired_at + 560.days)

      # Once expired, renew is refused and tablet must be paired again.
      travel_to(paired_at + 560.days) { renew! }
      expect_refused("expired")
    end

    it "answers a renewal in the instant of pairing with the unchanged tablet and writes no audit row" do
      expect(renew!).to have_http_status(:ok), response.body
      expect(response.parsed_body["device"]).to include(
        "expires_at" => (paired_at + 90.days).utc.iso8601,
        "renew_limit_at" => nil
      )
      expect(device_row.expires_at).to eq(paired_at + 90.days)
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

    it "fires 7d and 1d reminders cleanly for 30-day, 180-day, and 365-day setups" do
      [ 30, 180, 365 ].each do |days|
        expect(update_settings!({ pairing_duration_days: days })).to have_http_status(:ok)
        kiosk = pair_kiosk!("Tablet #{days}d")
        expiry = paired_at + days.days

        travel_to(expiry - 7.days) { described_class.perform_now }
        device_events = renewal_events.select { |e| e.metadata["kiosk_device_id"] == kiosk[:id].to_i }
        expect(device_events.map { |e| [ e.metadata["window"], e.metadata["renewable"] ] }).to eq([ [ "7d", true ] ])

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
      "a company that isn't a demo" => ->(_spec) { allow_any_instance_of(Company).to receive(:demo?).and_return(false) },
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

    it "is scheduled hourly in production" do
      recurring = YAML.load_file(Rails.root.join("config/recurring.yml")).fetch("production")
      expect(recurring.fetch("remind_timekeeping_kiosk_renewals")).to include(
        "class" => "TimekeepingKioskRenewalReminderJob", "schedule" => "every hour at minute 20"
      )
    end
  end
end
