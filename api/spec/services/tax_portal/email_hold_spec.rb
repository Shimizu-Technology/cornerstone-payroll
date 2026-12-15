# frozen_string_literal: true

require "rails_helper"

# #1313: the Tax-only hold on client-portal email. Every organization, live or
# demo, is held unless TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS lists it, a
# malformed list holds them all, and the hold never touches the
# deployment-wide PORTAL_EMAIL_NOTIFICATIONS_ENABLED flag that Payroll,
# Employee and W-9 email share.
RSpec.describe TaxPortal::EmailHold, :portal_notifications do
  include ActiveSupport::Testing::TimeHelpers
  include TaxPracticeRequestHelpers

  let(:env_key) { described_class::ENV_KEY }
  let(:portal_domain) { "portal-hold.example.test" }
  let(:organization) { create(:organization, portal_host_label: "hold-firm") }
  let(:tax_admin) { create(:user, organization: organization, company: nil, role: :tax_only) }

  around do |example|
    keys = [ env_key, "TAX_PORTAL_BASE_DOMAIN", "DEMO_EMAIL_ALLOWLIST" ]
    previous = keys.to_h { |key| [ key, ENV.fetch(key, nil) ] }
    ENV.delete(env_key)
    ENV["TAX_PORTAL_BASE_DOMAIN"] = portal_domain
    ENV["DEMO_EMAIL_ALLOWLIST"] = "allowed.client@example.org"
    TaxPortalOriginRegistry.invalidate!
    example.run
  ensure
    previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    TaxPortalOriginRegistry.invalidate!
  end

  def release!(value)
    ENV[env_key] = value
  end

  def invited_link!(email, org = organization)
    client = as_tax_staff(org) { TaxClient.create!(organization: org, first_name: "Sample", last_name: "Client", email: email) }
    TenantScope.as_tax_system(reason: "Spec invited portal link", actor: "spec", organization_id: org.id) do
      TaxClientAccountLink.create!(organization: org, tax_client: client, relationship: "self", authorization_basis: "self",
        status: "invited", invited_email: email, invite_token_digest: SecureRandom.hex(32), invite_expires_at: 3.days.from_now)
    end
  end

  def deliver(link, org = organization)
    TaxPortal::InviteEmail.deliver(organization: org, link: link, raw_token: "raw-invite-secret")
  end

  def held_entries
    tax_audit_entries.select { |entry| entry.action == "tax_portal_email#held" }
  end

  describe ".status_for" do
    let(:second) { create(:organization) }
    let(:third) { create(:organization) }

    it "holds every organization while the variable is unset, blank or whitespace" do
      [ nil, "", "   " ].each do |value|
        value.nil? ? ENV.delete(env_key) : release!(value)
        expect(described_class.status_for(organization))
          .to eq(organization_id: organization.id, held: true, released: false, reason: "env_unset")
        expect(described_class.held?(organization)).to be(true)
        expect(described_class.released?(organization)).to be(false)
      end
    end

    it "holds every organization when any entry is malformed, never reading the list in part" do
      [ "*", "all", "0", "-1", "01", "1abc", "1,", ",1", "1,,2", "1;2", "1 2", "+1", "1.0" ].each do |value|
        release!(value.gsub("1", organization.id.to_s))
        [ organization, second ].each do |org|
          expect(described_class.status_for(org)).to eq(organization_id: org.id, held: true, released: false,
            reason: "invalid_configuration"), "#{value.inspect} released organization #{org.id}"
        end
      end
    end

    it "holds every organization when an entry uses non-ASCII digits" do
      # Arabic-Indic one, fullwidth one, Devanagari one, and each beside a valid ID.
      [ "\u0661", "\uFF11", "\u0967", "#{organization.id},\u0661", "\uFF11#{organization.id}" ].each do |value|
        release!(value)
        expect(described_class.held?(organization)).to be(true), "#{value.inspect} released the organization"
        expect(described_class.status_for(organization)).to eq(organization_id: organization.id, held: true, released: false,
          reason: "invalid_configuration")
      end
    end

    it "releases only the listed organizations" do
      release!("#{organization.id}, #{third.id}")

      expect(described_class.status_for(organization))
        .to eq(organization_id: organization.id, held: false, released: true, reason: "released")
      expect(described_class.released?(third)).to be(true)
      expect(described_class.status_for(second))
        .to eq(organization_id: second.id, held: true, released: false, reason: "organization_not_released")
    end

    it "holds a missing, unsaved or non-organization argument even when the list is valid" do
      release!(organization.id.to_s)

      [ nil, Organization.new(name: "Unsaved"), organization.id, "#{organization.id}" ].each do |argument|
        expect(described_class.status_for(argument))
          .to eq(organization_id: nil, held: true, released: false, reason: "missing_organization")
      end
    end

    it "never echoes the raw variable" do
      release!("#{organization.id},all")

      expect(described_class.status_for(organization).to_json).not_to include("all")
    end
  end

  describe "TaxPortal::InviteEmail" do
    before do
      allow(PortalNotifications::Transport).to receive(:deliver).and_call_original
    end

    it "holds by default, audits the hold with no address or token, and never reaches the transport" do
      link = invited_link!("first.client@example.org")

      with_portal_email do
        expect(TaxPortal::InviteEmail.delivery_configured?).to be(true)
        expect(TaxPortal::InviteEmail.delivery_allowed_for?(organization)).to be(false)
        Current.set(user: tax_admin) { expect(deliver(link)).to eq(:held) }
        expect(captured_portal_emails).to be_empty
      end

      expect(PortalNotifications::Transport).not_to have_received(:deliver)
      entry = held_entries.sole
      expect(entry).to have_attributes(organization_id: organization.id, event_category: "security", outcome: "denied",
        actor_type: "staff", actor_user_id: tax_admin.id, resource_type: "TaxClientAccountLink",
        resource_id: link.id.to_s, tax_client_id: link.tax_client_id)
      expect(entry.metadata).to eq("channel" => TaxPortal::InviteEmail::CHANNEL, "reason" => "env_unset", "env_key" => env_key)
      expect(entry.attributes.to_json).not_to include("@example.org", "raw-invite-secret", link.invite_token_digest)
    end

    it "audits as the system with no actor, inside or outside the Tax staff scope" do
      link = invited_link!("first.client@example.org")
      release!("#{organization.id},")

      with_portal_email do
        expect(deliver(link)).to eq(:held)
        expect(as_tax_staff(organization) { deliver(link) }).to eq(:held)
      end

      expect(held_entries.map { |entry| [ entry.actor_type, entry.actor_user_id, entry.metadata["reason"] ] })
        .to eq([ [ "system", nil, "invalid_configuration" ] ] * 2)
    end

    it "still holds the email when the audit write fails" do
      link = invited_link!("first.client@example.org")
      allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "audit down")
      allow(PayrollTelemetry).to receive(:log).and_call_original

      with_portal_email { expect(deliver(link)).to eq(:held) }

      expect(PortalNotifications::Transport).not_to have_received(:deliver)
      expect(PayrollTelemetry).to have_received(:log)
        .with(:warn, "tax_portal_email#held", organization_id: organization.id, reason: "env_unset", channel: "tax_portal_invite")
      expect(PayrollTelemetry).to have_received(:log)
        .with(:error, "tax_portal_email#held_audit_failed", organization_id: organization.id, error_class: "ActiveRecord::StatementInvalid")
    end

    it "sends once the organization is released, and holds another organization that isn't" do
      link = invited_link!("first.client@example.org")
      other = create(:organization, portal_host_label: "other-firm")
      other_link = invited_link!("other.client@example.org", other)
      release!(organization.id.to_s)

      with_portal_email do
        expect(TaxPortal::InviteEmail.delivery_allowed_for?(organization)).to be(true)
        expect(deliver(link)).to eq(:captured)
        expect(deliver(other_link, other)).to eq(:held)
        expect(captured_portal_emails.flat_map { |email| Array(email[:to]) }).to eq([ "first.client@example.org" ])
      end
      expect(held_entries.map(&:organization_id)).to eq([ other.id ])
    end

    describe "in a demo organization" do
      let(:organization) { create(:organization, demo: true, portal_host_label: "hold-demo") }

      it "holds until released, then DemoOutbound still governs the recipient" do
        allowed = invited_link!("allowed.client@example.org")
        unlisted = invited_link!("real.person@example.org")

        with_portal_email do
          expect(deliver(allowed)).to eq(:held)
          release!(organization.id.to_s)
          expect(deliver(allowed)).to eq(:captured)
          expect(deliver(unlisted)).to eq(:skipped)
          expect(captured_portal_emails.flat_map { |email| Array(email[:to]) }).to eq([ "allowed.client@example.org" ])
        end
        expect(held_entries.size).to eq(1)
        expect(tax_audit_entries.map(&:action)).to include("outbound#recipient_refused")
      end
    end
  end

  # The Tax hold is its own switch: with Tax email held and the deployment-wide
  # flag on, Payroll, Employee and W-9 email still go out.
  describe "other email on the deployment" do
    let(:company) { create(:company, organization: organization) }

    it "keeps Payroll portal, Employee invite and W-9 email flowing while Tax email is held" do
      link = invited_link!("first.client@example.org")
      staff = create(:user, company: company, role: "admin", email: "staff.reviewer@example.test")
      client = create(:user, company: company, role: "client")
      PortalNotificationRecipient.create!(company: company, user: staff)
      thread = create(:client_portal_thread, company: company, created_by: client, subject: "Question")
      employee = create(:employee, company: company, email: "drew@example.net")
      employee_link = EmployeeAccountLink.new(company: company, employee: employee, invite_email: "drew@example.net",
        invite_token_digest: "a" * 64, invite_expires_at: 3.days.from_now)
      allow(EmployeeLinks::AppUrl).to receive(:invite_url).and_return("https://employees.example.test/join")
      allow(PortalNotifications::Transport).to receive(:deliver).and_call_original

      with_portal_email do
        expect(described_class.held?(organization)).to be(true)
        expect(PortalNotifications.delivery_enabled?).to be(true)

        PortalNotifications.message_created!(create(:client_portal_message, client_portal_thread: thread, company: company, author: client))
        travel_to(3.minutes.from_now) { PortalNotifications::Dispatcher.run! }
        expect(EmployeeLinks::InviteEmail.deliver(link: employee_link, token: "token", path: "sign_up")).to eq(:captured)
        expect(W9Notifications::InviteEmail.deliver_receipt(company: company, email: "vendor@example.net",
          received_on: Date.new(2026, 12, 1), submission_id: 1)).to eq(:captured)
        expect(deliver(link)).to eq(:held)

        expect(captured_portal_emails.flat_map { |email| Array(email[:to]) })
          .to eq([ "staff.reviewer@example.test", "drew@example.net", "vendor@example.net" ])
      end
      expect(PortalNotifications::Transport).to have_received(:deliver).exactly(3).times
      expect(held_entries.size).to eq(1)
    end
  end
end
