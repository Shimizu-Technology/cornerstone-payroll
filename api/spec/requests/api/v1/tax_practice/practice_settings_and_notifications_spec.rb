# frozen_string_literal: true

require "rails_helper"

# p2.10 (#978): organization Tax Practice settings and Tax Practice
# notifications, for Tax admins (tax_role "admin") only.
RSpec.describe "Api::V1::TaxPractice settings and notifications", type: :request do
  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:admin) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tps_admin") }
  let(:employee) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tps_employee") }
  let(:payroll_company) { create(:company, organization: organization) }
  let(:org_admin) { create(:user, organization: organization, company: payroll_company, role: :admin, clerk_id: "user_tps_payroll") }
  let(:settings_path) { "/api/v1/tax_practice/settings" }
  let(:notifications_path) { "/api/v1/tax_practice/notifications" }
  let!(:client) { as_tax_staff(organization) { TaxClient.create!(organization: organization, first_name: "Avery", last_name: "Sample") } }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    tax_grant!(admin, organization, tax_role: "admin")
    tax_grant!(employee, organization)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def settings_count
    as_tax_staff(organization) { TaxPracticeSetting.count }
  end

  def create_notification!(**attributes)
    post notifications_path, headers: tax_sign_in(admin), as: :json,
      params: { notification: { kind: "general", subject: "Follow up", tax_client_id: client.id }.merge(attributes) }
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.fetch("notification")
  end

  describe "settings" do
    it "reads the defaults without writing, then saves an admin's edit under the organization's lock" do
      get settings_path, headers: tax_sign_in(admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("settings")).to include("transmittal_prefix" => "TR", "saved" => false,
        "firm_display_name" => organization.name, "number_format" => "TR-YYYY-NNNN", "notify_on_transmittal_sent" => false)
      expect(settings_count).to eq(0)
      expect(tax_audit_entries.last).to have_attributes(event_category: "read", resource_type: "TaxPracticeSetting")

      patch settings_path, headers: tax_sign_in(admin), as: :json,
        params: { settings: { transmittal_prefix: "cts", firm_name: "Sample Tax Office", firm_email: "Office@Example.test",
          default_tax_year: 2026, notify_on_transmittal_sent: true } }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("settings")).to include("transmittal_prefix" => "CTS", "saved" => true,
        "firm_email" => "office@example.test", "default_tax_year" => 2026, "notify_on_transmittal_sent" => true)
      entry = tax_audit_entries.last
      expect(entry).to have_attributes(event_category: "mutation", outcome: "success", resource_type: "TaxPracticeSetting")
      expect(entry.metadata.fetch("changed_fields")).to include("transmittal_prefix", "firm_name", "firm_email")
      expect(entry.metadata.to_json).not_to include("Sample Tax Office")

      # Whitespace and case the save would normalize away change nothing.
      patch settings_path, headers: tax_sign_in(admin), as: :json,
        params: { settings: { firm_name: "  Sample   Tax Office ", firm_email: " OFFICE@example.test ", transmittal_prefix: "cts" } }
      expect(tax_audit_entries.last).to have_attributes(event_category: "read")
      expect(tax_audit_entries.last.metadata).to include("unchanged" => true)
      expect(settings_count).to eq(1)
    end

    it "refuses an unsafe prefix and invalid values with a logged 422, and leaves no row behind" do
      [ { transmittal_prefix: "TR/../x" }, { transmittal_prefix: "TR\r\nX" }, { transmittal_prefix: "1TR" },
        { default_tax_year: 1800 }, { firm_email: "not-an-email" }, { firm_name: "x" * 201 } ].each do |change|
        patch settings_path, headers: tax_sign_in(admin), as: :json, params: { settings: change }
        expect(response).to have_http_status(:unprocessable_content), change.inspect
        expect(response.parsed_body.fetch("code")).to eq("tax_practice_settings_invalid")
        expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
      end
      expect(settings_count).to eq(0)
    end

    it "is for Tax admins only: Tax employees and Payroll-only admins are refused and logged" do
      get settings_path, headers: tax_sign_in(employee)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("tax_admin_required")
      patch settings_path, headers: tax_sign_in(employee), as: :json, params: { settings: { transmittal_prefix: "X" } }
      expect(response).to have_http_status(:forbidden)
      expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 403, actor_user_id: employee.id)

      get settings_path, headers: tax_sign_in(org_admin)
      expect(response.parsed_body.fetch("code")).to eq("tax_grant_required")
      expect(settings_count).to eq(0)
      expect(payroll_audit_actions.grep(/tax_practice/)).to be_empty
    end

    it "makes a front-desk tablet code for Tax admins only, shown once and never logged" do
      post "#{settings_path}/front_desk_code", headers: tax_sign_in(admin), as: :json
      expect(response).to have_http_status(:created), response.body
      body = response.parsed_body.fetch("front_desk_code")
      expect(TaxIntakeOfficeToken.verify(body.fetch("code"))).to eq(TaxIntakeOfficeToken::Claims.new(organization_id: organization.id))
      expect(Time.iso8601(body.fetch("expires_at"))).to be_within(1.minute).of(365.days.from_now)
      expect(response.headers["Cache-Control"]).to include("no-store")
      entry = tax_audit_entries.last
      expect(entry).to have_attributes(event_category: "mutation", outcome: "success", action: "tax_intake.front_desk_code_created",
        actor_user_id: admin.id, organization_id: organization.id)
      expect(entry.metadata.to_json).not_to include(body.fetch("code"))
      expect(settings_count).to eq(0)

      post "#{settings_path}/front_desk_code", headers: tax_sign_in(employee), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("tax_admin_required")
      post "#{settings_path}/front_desk_code", headers: tax_sign_in(org_admin), as: :json
      expect(response.parsed_body.fetch("code")).to eq("tax_grant_required")
    end

    it "surfaces runtime_regions parity and enforces editable compliance policy defaults and statutory floors" do
      get settings_path, headers: tax_sign_in(admin)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body.fetch("settings")
      expect(body).to include(
        "hosting_region_policy" => "us_only",
        "expected_storage_region" => "us-west-2",
        "expected_database_region" => "aws-us-west-2",
        "default_consent_expiry_days" => 365,
        "return_retention_years" => 7,
        "audit_log_retention_years" => 7,
        "backup_object_lock_days" => 30,
        "infected_file_policy" => "delete_immediately"
      )
      expect(body.fetch("runtime_regions")).to include("policy" => "us_only", "demo_exempt" => false)

      # Non-super_admin Tax admin cannot weaken hosting_region_policy
      patch settings_path, headers: tax_sign_in(admin), as: :json, params: {
        settings: { hosting_region_policy: "us_preferred_interim_apac" }
      }
      expect(response).to have_http_status(:forbidden), response.body
      expect(response.parsed_body.fetch("code")).to eq("hosting_region_policy_super_admin_required")
      expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 403)

      # Non-super_admin Tax admin can still edit retention targets and acknowledge contractor notice (server-stamped)
      patch settings_path, headers: tax_sign_in(admin), as: :json, params: {
        settings: {
          return_retention_years: 8,
          audit_log_retention_years: 10,
          backup_object_lock_days: 45,
          contractor_notice_version: "2026.12.1",
          contractor_notice_acknowledged_at: "2020-01-01T00:00:00Z"
        }
      }
      expect(response).to have_http_status(:ok), response.body
      updated = response.parsed_body.fetch("settings")
      expect(updated).to include(
        "hosting_region_policy" => "us_only",
        "return_retention_years" => 8,
        "audit_log_retention_years" => 10,
        "backup_object_lock_days" => 45,
        "contractor_notice_version" => "2026.12.1"
      )
      expect(Time.iso8601(updated.fetch("contractor_notice_acknowledged_at"))).to be_within(10.seconds).of(Time.current)

      # Platform super_admin with Tax admin grant CAN change hosting_region_policy and audits old -> new
      super_admin = create(:user, organization: organization, company: payroll_company, role: :super_admin, clerk_id: "user_tps_super")
      tax_grant!(super_admin, organization, tax_role: "admin")
      patch settings_path, headers: tax_sign_in(super_admin), as: :json, params: {
        settings: { hosting_region_policy: "us_preferred_interim_apac" }
      }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("settings", "hosting_region_policy")).to eq("us_preferred_interim_apac")
      expect(tax_audit_entries.last.metadata).to include(
        "previous_hosting_region_policy" => "us_only",
        "hosting_region_policy" => "us_preferred_interim_apac"
      )

      # Statutory floors enforced with 422
      [ { return_retention_years: 2 }, { audit_log_retention_years: 5 } ].each do |bad|
        patch settings_path, headers: tax_sign_in(admin), as: :json, params: { settings: bad }
        expect(response).to have_http_status(:unprocessable_content), bad.inspect
        expect(response.parsed_body.fetch("code")).to eq("tax_practice_settings_invalid")
      end
      patch settings_path, headers: tax_sign_in(super_admin), as: :json, params: { settings: { hosting_region_policy: "offshore" } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("tax_practice_settings_invalid")
    end
  end

  describe "notifications" do
    let(:tax_return) { as_tax_staff(organization) { TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026) } }
    let(:transmittal) do
      as_tax_staff(organization) { TaxTransmittal.create_numbered!({ tax_client: client, tax_return: tax_return }, organization: organization) }
    end

    it "records a notification about a client's transmittal, then marks it read and dismisses it" do
      body = create_notification!(kind: "document_request", tax_transmittal_id: transmittal.id, tax_client_id: nil,
        body_preview: "Please bring your W-2", metadata: { source: "front_desk", attempt: 1 })
      expect(body).to include("status" => "pending", "channel" => "in_app", "tax_client_id" => client.id,
        "tax_transmittal_id" => transmittal.id, "created_by_id" => admin.id, "metadata" => { "source" => "front_desk", "attempt" => 1 })
      entry = tax_audit_entries.last
      expect(entry).to have_attributes(event_category: "mutation", resource_type: "TaxPracticeNotification", tax_client_id: client.id)
      expect(entry.metadata.to_json).not_to include("W-2", "Follow up")

      get notifications_path, headers: tax_sign_in(admin), params: { status: "pending", tax_client_id: client.id }
      expect(response.parsed_body.fetch("notifications").pluck("id")).to eq([ body.fetch("id") ])

      post "#{notifications_path}/#{body.fetch('id')}/mark_read", headers: tax_sign_in(admin)
      expect(response.parsed_body.dig("notification", "status")).to eq("read")
      expect(response.parsed_body.dig("notification", "read_at")).to be_present
      post "#{notifications_path}/#{body.fetch('id')}/mark_read", headers: tax_sign_in(admin)
      expect(tax_audit_entries.last).to have_attributes(event_category: "read")

      post "#{notifications_path}/#{body.fetch('id')}/dismiss", headers: tax_sign_in(admin)
      expect(response.parsed_body.dig("notification", "status")).to eq("dismissed")
      patch "#{notifications_path}/#{body.fetch('id')}", headers: tax_sign_in(admin), as: :json,
        params: { notification: { status: "pending" } }
      expect(response.parsed_body.fetch("code")).to eq("invalid_status_transition")
      expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 422)
    end

    it "refuses another client's return, nested metadata, unknown kinds and a missing email recipient" do
      other_client = as_tax_staff(organization) { TaxClient.create!(organization: organization, first_name: "Other", last_name: "Client") }
      post notifications_path, headers: tax_sign_in(admin), as: :json,
        params: { notification: { kind: "general", subject: "x", tax_client_id: other_client.id, tax_return_id: tax_return.id } }
      expect(response.parsed_body.fetch("code")).to eq("notification_invalid")
      [ { metadata: { nested: { deep: true } } }, { metadata: [ 1 ] }, { kind: "spam" }, { channel: "email" },
        { channel: "sms" }, { subject: "" } ].each do |change|
        post notifications_path, headers: tax_sign_in(admin), as: :json,
          params: { notification: { kind: "general", subject: "x" }.merge(change) }
        expect(response).to have_http_status(:unprocessable_content), change.inspect
      end
      expect(as_tax_staff(organization) { TaxPracticeNotification.count }).to eq(0)
    end

    it "never records email to a non-allow-listed address as sent for a demo organization" do
      demo_org = create(:organization, demo: true)
      demo_admin = create(:user, organization: demo_org, company: nil, role: :tax_only, clerk_id: "user_tps_demo")
      tax_workspace_on!(demo_org)
      tax_grant!(demo_admin, demo_org, tax_role: "admin")
      allow(DemoOutbound).to receive(:allowlist).and_return(Set["allowed@demo.example"])
      expect(DemoOutbound).not_to receive(:scoped)

      post notifications_path, headers: tax_sign_in(demo_admin), as: :json,
        params: { notification: { kind: "general", subject: "x", channel: "email", status: "sent", recipient_email: "real@client.example" } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("demo_recipient_refused")
      refusal = tax_audit_entries.find { |row| row.action == "outbound#recipient_refused" }
      expect(refusal).to have_attributes(organization_id: demo_org.id, outcome: "denied")
      expect(refusal.metadata.to_json).not_to include("real@client.example")

      post notifications_path, headers: tax_sign_in(demo_admin), as: :json,
        params: { notification: { kind: "general", subject: "x", channel: "email", status: "sent", recipient_email: "allowed@demo.example" } }
      expect(response).to have_http_status(:created), response.body
      sent_id = response.parsed_body.dig("notification", "id")

      # Recording the send to an allow-listed address, then swapping the
      # address, is refused; so is a manual send to an outside address.
      patch "#{notifications_path}/#{sent_id}", headers: tax_sign_in(demo_admin), as: :json,
        params: { notification: { recipient_email: "real@client.example" } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("demo_recipient_refused")
      expect(as_tax_staff(demo_org) { TaxPracticeNotification.find(sent_id).recipient_email }).to eq("allowed@demo.example")

      post notifications_path, headers: tax_sign_in(demo_admin), as: :json,
        params: { notification: { kind: "general", subject: "x", channel: "manual", status: "sent", recipient_email: "real@client.example" } }
      expect(response.parsed_body.fetch("code")).to eq("demo_recipient_refused")

      # A pending email to an outside address that was never sent can still be dismissed.
      post notifications_path, headers: tax_sign_in(demo_admin), as: :json,
        params: { notification: { kind: "general", subject: "x", channel: "email", recipient_email: "real@client.example" } }
      expect(response).to have_http_status(:created), response.body
      post "#{notifications_path}/#{response.parsed_body.dig('notification', 'id')}/dismiss", headers: tax_sign_in(demo_admin)
      expect(response.parsed_body.dig("notification", "status")).to eq("dismissed")
      expect(payroll_audit_actions).not_to include("outbound#recipient_refused")
    end

    it "refuses multibyte metadata over the stored size limit with a logged 422, never a 500" do
      # 20 keys of 200 CJK characters: within the key and length caps, about 12 KB stored.
      big = (1..20).to_h { |index| [ "note_#{index}", "税" * 200 ] }
      post notifications_path, headers: tax_sign_in(admin), as: :json,
        params: { notification: { kind: "general", subject: "x", metadata: big } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/Metadata is too large/))
      expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)

      body = create_notification!
      allow_any_instance_of(TaxPracticeNotification).to receive(:valid?).and_return(true)
      patch "#{notifications_path}/#{body.fetch('id')}", headers: tax_sign_in(admin), as: :json,
        params: { notification: { metadata: big } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "notification_invalid", "error" => a_string_matching(/database check/))
      expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
      expect(as_tax_staff(organization) { TaxPracticeNotification.find(body.fetch("id")).metadata }).to eq({})
    end

    it "fixes the recipient once a notification is sent" do
      body = create_notification!(channel: "email", recipient_email: "first@example.test", status: "sent")
      patch "#{notifications_path}/#{body.fetch('id')}", headers: tax_sign_in(admin), as: :json,
        params: { notification: { recipient_email: "second@example.test" } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/can't change once the notification is sent/))
      expect(as_tax_staff(organization) { TaxPracticeNotification.find(body.fetch("id")).recipient_email }).to eq("first@example.test")
    end

    it "is for Tax admins only, and hides another organization's notifications" do
      body = create_notification!
      get notifications_path, headers: tax_sign_in(employee)
      expect(response.parsed_body.fetch("code")).to eq("tax_admin_required")
      post "#{notifications_path}/#{body.fetch('id')}/dismiss", headers: tax_sign_in(employee)
      expect(response).to have_http_status(:forbidden)
      get notifications_path, headers: tax_sign_in(org_admin)
      expect(response.parsed_body.fetch("code")).to eq("tax_grant_required")

      other_admin = create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_tps_other")
      tax_workspace_on!(other_org)
      tax_grant!(other_admin, other_org, tax_role: "admin")
      get "#{notifications_path}/#{body.fetch('id')}", headers: tax_sign_in(other_admin)
      expect(response).to have_http_status(:not_found)
      expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 404, organization_id: other_org.id)
      expect(as_tax_staff(organization) { TaxPracticeNotification.find(body.fetch("id")).status }).to eq("pending")
    end

    it "leaves automatic client status emails out: they are listed and stopped on the return page" do
      staff_note = create_notification!
      stage_notice = as_tax_staff(organization) do
        TaxPracticeNotification.create!(organization: organization, tax_client: client, tax_return: tax_return,
          kind: "return_update", channel: "email", status: "pending", recipient_email: "avery.sample@example.test",
          subject: "We received your documents", deliver_after: 5.minutes.from_now, dedupe_key: "stage-entry-999")
      end
      get notifications_path, headers: tax_sign_in(admin)
      expect(response.parsed_body.fetch("notifications").pluck("id")).to eq([ staff_note.fetch("id") ])

      get "#{notifications_path}/#{stage_notice.id}", headers: tax_sign_in(admin)
      expect(response).to have_http_status(:not_found)
      post "#{notifications_path}/#{stage_notice.id}/dismiss", headers: tax_sign_in(admin)
      expect(response).to have_http_status(:not_found)
      expect(as_tax_staff(organization) { TaxPracticeNotification.find(stage_notice.id).status }).to eq("pending")
    end
  end
end
