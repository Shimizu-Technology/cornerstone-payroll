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

  describe "POST renew" do
    it "moves the expiry to now + 30 days, capped at 90 days from pairing, clears both reminders and audits" do
      expect(device_row.expires_at).to eq(paired_at + 30.days)
      in_company do
        device_row.update!(renewal_7d_reminded_at: paired_at + 23.days, renewal_1d_reminded_at: paired_at + 29.days)
      end

      travel_to(paired_at + 25.days) do
        expect(renew!).to have_http_status(:ok), response.body
        expect(response.parsed_body["device"]).to include("expires_at" => (paired_at + 55.days).utc.iso8601,
          "renew_limit_at" => (paired_at + 90.days).utc.iso8601)
      end
      expect(device_row).to have_attributes(expires_at: paired_at + 55.days, renewal_7d_reminded_at: nil, renewal_1d_reminded_at: nil)
      audit = in_company { AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#device_renewed").sole }
      expect(audit.metadata).to include("kiosk_device_id" => @device[:id].to_i,
        "previous_expires_at" => (paired_at + 30.days).utc.iso8601, "expires_at" => (paired_at + 55.days).utc.iso8601)

      # Near the limit the expiry stops at paired_at + 90 days; renewing again can't move it.
      travel_to(paired_at + 50.days) { expect(renew!).to have_http_status(:ok) }
      expect(device_row.expires_at).to eq(paired_at + 80.days)
      travel_to(paired_at + 70.days) { expect(renew!).to have_http_status(:ok) }
      expect(device_row.expires_at).to eq(paired_at + 90.days)
      travel_to(paired_at + 85.days) { renew! }
      expect_refused("pairing_age_limit")
      travel_to(paired_at + 90.days) { renew! }
      expect_refused("expired")
    end

    it "answers a renewal in the instant of pairing with the unchanged tablet, not the 90-day limit" do
      expect(renew!).to have_http_status(:ok), response.body
      expect(response.parsed_body["device"]).to include("expires_at" => (paired_at + 30.days).utc.iso8601,
        "renew_limit_at" => (paired_at + 90.days).utc.iso8601)
      expect(device_row.expires_at).to eq(paired_at + 30.days)
      expect(in_company { AuditLog.where(company_id: company.id, action: "timekeeping_kiosk#device_renewed").count }).to eq(0)
    end

    it "refuses revoked, pending, re-pair-required, expired and archived-site tablets" do
      travel_to(paired_at + 31.days) { renew! }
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
      expect(device_row.expires_at).to eq(paired_at + 30.days)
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
      expect(device_row.expires_at).to eq(paired_at + 30.days)
    end
  end

  describe TimekeepingKioskRenewalReminderJob do
    it "runs with no tenant scope and emails the kiosk admins once at 7 days and once at 1 day" do
      expect(TenantScope.current).to be_nil
      travel_to(paired_at + 22.days + 23.hours) { described_class.perform_now }
      expect(renewal_events).to be_empty
      expect(device_row.renewal_7d_reminded_at).to be_nil

      travel_to(paired_at + 23.days) { described_class.perform_now }
      seven_day = renewal_events.sole
      expect(seven_day.metadata).to include("window" => "7d", "kiosk_device_id" => @device[:id].to_i,
        "device_name" => "Counter Tablet", "site_name" => "Tamuning Clinic")
      expect(device_row.renewal_7d_reminded_at).to eq(paired_at + 23.days)
      expect(device_row.renewal_1d_reminded_at).to be_nil
      # Kiosk admins only: listed staff who can manage the company's kiosks.
      expect(in_company { seven_day.deliveries.pluck(:user_id) }).to eq([ admin.id ])
      email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "immediate", events: [ seven_day ])
      expect(email.lines).to include("Counter Tablet at Tamuning Clinic: setup ends in 7 days.")
      expect(email.link).to end_with("/companies/#{company.id}/timekeeping-kiosks")

      # Hourly runs skip a device whose column is set.
      travel_to(paired_at + 23.days + 1.hour) { described_class.perform_now }
      travel_to(paired_at + 28.days + 23.hours) { described_class.perform_now }
      expect(renewal_events.size).to eq(1)

      travel_to(paired_at + 29.days) { described_class.perform_now }
      expect(renewal_events.size).to eq(2)
      expect(renewal_events.last.metadata["window"]).to eq("1d")
      expect(device_row.renewal_1d_reminded_at).to eq(paired_at + 29.days)
      email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "immediate", events: [ renewal_events.last ])
      expect(email.lines).to include("Counter Tablet at Tamuning Clinic: setup ends in 1 day.")

      travel_to(paired_at + 29.days + 2.hours) { described_class.perform_now }
      expect(renewal_events.size).to eq(2)

      # Renew clears both, so the new expiry gets its own two reminders.
      travel_to(paired_at + 29.days + 3.hours) { expect(renew!).to have_http_status(:ok) }
      expect(device_row).to have_attributes(renewal_7d_reminded_at: nil, renewal_1d_reminded_at: nil)
      new_expiry = device_row.expires_at
      travel_to(new_expiry - 7.days) { described_class.perform_now }
      expect(renewal_events.size).to eq(3)
      expect(renewal_events.last.metadata).to include("window" => "7d", "expires_at" => new_expiry.utc.iso8601)
    end

    it "sends only the 1-day email to a device first seen inside a day, and skips tablets that can't be renewed" do
      second = pair_kiosk!("Annex Tablet")
      revoked = pair_kiosk!("Revoked Tablet")
      post "/api/v1/admin/timekeeping_kiosks/#{revoked[:id]}/revoke", params: {}.to_json, headers: admin_headers

      travel_to(paired_at + 29.days + 12.hours) { described_class.perform_now }
      windows = renewal_events.map { |event| event.metadata.values_at("kiosk_device_id", "window") }
      expect(windows).to contain_exactly([ @device[:id].to_i, "1d" ], [ second[:id].to_i, "1d" ])
      expect(device_row).to have_attributes(renewal_7d_reminded_at: be_present, renewal_1d_reminded_at: be_present)
      expect(device_row(revoked[:id])).to have_attributes(renewal_7d_reminded_at: nil, renewal_1d_reminded_at: nil)

      # Expired tablets aren't reminded either.
      travel_to(paired_at + 31.days) { described_class.perform_now }
      expect(renewal_events.size).to eq(2)
    end

    it "skips a tablet at an archived site" do
      # archive_site! refuses sites with active kiosks; set archived directly to test defense-in-depth on renew.
      in_company { TimekeepingSite.find(@site).update!(status: "archived", archived_at: Time.current, archived_by_user: admin) }
      travel_to(paired_at + 23.days) { described_class.perform_now }
      expect(renewal_events).to be_empty
      expect(device_row.renewal_7d_reminded_at).to be_nil
    end

    it "tells a tablet at its 90-day limit to be set up again, not renewed" do
      in_company { TimekeepingKioskDevice.find(@device[:id]).update!(expires_at: paired_at + 90.days) }

      travel_to(paired_at + 83.days) { described_class.perform_now }
      event = renewal_events.sole
      expect(event.metadata).to include("window" => "7d", "renewable" => false, "expires_at" => (paired_at + 90.days).utc.iso8601)
      email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "immediate", events: [ event ])
      expect(email.lines).to include("Counter Tablet at Tamuning Clinic: setup ends in 7 days.")
      expect(email.lines.join(" ")).to include("Set it up again in Site kiosks with a new code")
      expect(email.lines.join(" ")).not_to include("Renew it")
    end

    it "marks a renewable tablet's reminder as renewable, with the renew copy" do
      travel_to(paired_at + 23.days) { described_class.perform_now }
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
        travel_to(paired_at + 23.days) { described_class.perform_now }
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
