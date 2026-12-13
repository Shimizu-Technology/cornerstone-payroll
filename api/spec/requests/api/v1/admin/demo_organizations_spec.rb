# frozen_string_literal: true

require "rails_helper"

# p2.03 (#970): immutable demo organizations and their outbound allow-list.
RSpec.describe "Demo organizations", type: :request do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:super_admin) { create(:user, organization: organization, company: company, role: :super_admin, clerk_id: "user_demo_super") }

  around do |example|
    originals = %w[REQUIRE_MFA DEMO_EMAIL_ALLOWLIST].index_with { |key| ENV.fetch(key, nil) }
    ENV["REQUIRE_MFA"] = "false"
    ENV["DEMO_EMAIL_ALLOWLIST"] = "allowed@demo.example"
    example.run
  ensure
    originals.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def sign_in(user, fva: [ 0, 0 ], two_factor_enabled: true, act: nil)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
    payload = { "sub" => user.clerk_id, "iat" => Time.current.to_i, "fva" => fva, "two_factor_enabled" => two_factor_enabled }
    payload["act"] = act if act
    allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token).and_return(payload)
    { "Authorization" => "Bearer fake.jwt.token" }
  end

  def audit_rows(action)
    TenantScope.as_system(reason: "Read spec audit") { AuditLog.where(action: action).to_a }
  end

  describe "POST /api/v1/admin/organizations with demo" do
    it "creates a demo organization only with the platform admin's fresh second factor, and audits it" do
      post "/api/v1/admin/organizations", params: { organization: { name: "Harbor Demo Firm", demo: true } },
        headers: sign_in(super_admin, fva: [ 0, 30 ]), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")

      post "/api/v1/admin/organizations", params: { organization: { name: "Harbor Demo Firm", demo: true } },
        headers: sign_in(super_admin, act: { "sub" => "user_support" }), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(Organization.exists?(name: "Harbor Demo Firm")).to be(false)

      post "/api/v1/admin/organizations", params: { organization: { name: "Harbor Demo Firm", demo: true } },
        headers: sign_in(super_admin), as: :json
      expect(response).to have_http_status(:created), response.body
      demo = Organization.find_by!(name: "Harbor Demo Firm")
      expect(demo).to be_demo
      expect(response.parsed_body.dig("data", "demo")).to be(true)
      expect(audit_rows("organizations#demo_created").map(&:organization_id)).to eq([ demo.id ])
    end

    it "keeps organizations live by default and refuses non-platform admins" do
      post "/api/v1/admin/organizations", params: { organization: { name: "Live Firm" } }, headers: sign_in(super_admin, fva: [ 30, 30 ]), as: :json
      expect(response).to have_http_status(:created), response.body
      expect(Organization.find_by!(name: "Live Firm")).not_to be_demo

      org_admin = create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_demo_org_admin")
      post "/api/v1/admin/organizations", params: { organization: { name: "Sneaky Demo", demo: true } }, headers: sign_in(org_admin), as: :json
      expect(response).to have_http_status(:forbidden)
    end

    it "refuses changing demo on update" do
      patch "/api/v1/admin/organizations/#{organization.id}", params: { organization: { demo: true } }, headers: sign_in(super_admin), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("organization_demo_immutable")
      expect(organization.reload).not_to be_demo
    end
  end

  describe "immutability" do
    it "refuses flipping demo in the model and in the database trigger, both ways" do
      demo = create(:organization, demo: true)
      expect(demo.update(demo: false)).to be(false)
      expect(demo.errors[:demo]).to be_present
      expect(organization.update(demo: true)).to be(false)

      expect { Organization.transaction(requires_new: true) { demo.update_column(:demo, false) } }
        .to raise_error(ActiveRecord::StatementInvalid, /cannot be changed/)
      expect { Organization.transaction(requires_new: true) { Organization.where(id: organization.id).update_all(demo: true) } }
        .to raise_error(ActiveRecord::StatementInvalid, /cannot be changed/)
      expect(demo.reload).to be_demo
      expect(organization.reload).not_to be_demo
      expect { organization.update!(name: "Renamed Firm") }.not_to raise_error
    end
  end

  describe "DemoOutbound" do
    let(:demo_org) { create(:organization, demo: true) }
    let(:demo_org_company) { create(:company, organization: demo_org) }

    it "allow-lists every recipient for a demo organization, with or without a company" do
      expect(DemoOutbound.organization_permit?(organization: organization, email: "anyone@live.example", channel: "user_invite_email")).to be(true)
      expect(DemoOutbound.organization_permit?(organization: demo_org, email: "allowed@demo.example", channel: "user_invite_email")).to be(true)
      expect(DemoOutbound.organization_permit?(organization: demo_org, email: "real@client.example", channel: "user_invite_email")).to be(false)
      expect(DemoOutbound.permit?(company: demo_org_company, email: "real@client.example", channel: "payroll_reminder")).to be(false)
      expect(DemoOutbound.permit?(company: company, email: "real@client.example", channel: "payroll_reminder")).to be(true)

      refusals = audit_rows("outbound#recipient_refused")
      expect(refusals.map(&:organization_id).uniq).to eq([ demo_org.id ])
      expect(refusals.map(&:metadata).to_json).not_to include("real@client.example")
    end

    it "filters transport recipients inside a demo organization scope" do
      payload = { to: [ "allowed@demo.example", "real@client.example" ], subject: "Hello" }
      filtered = DemoOutbound.scoped(nil, organization: demo_org) { DemoOutbound.filter_payload(payload) }
      expect(filtered[:to]).to eq([ "allowed@demo.example" ])
      expect(filtered[:subject]).to eq("[Demo] Hello")
      expect(DemoOutbound.scoped(demo_org_company) { DemoOutbound.filter_payload(payload) }[:to]).to eq([ "allowed@demo.example" ])
      expect(DemoOutbound.scoped(company) { DemoOutbound.filter_payload(payload) }).to eq(payload)
    end

    it "records a Tax surface refusal in tax_audit_logs only, never in Payroll audit_logs" do
      payroll_before = audit_rows("outbound#recipient_refused").size
      expect(DemoOutbound.organization_permit?(organization: demo_org, email: "taxpayer@client.example", channel: "tax_portal_invite")).to be(false)

      expect(audit_rows("outbound#recipient_refused").size).to eq(payroll_before)
      tax_rows = TenantScope.as_tax_system(reason: "Read spec Tax audit", actor: "spec") do
        TaxAuditLog.where(action: "outbound#recipient_refused").to_a
      end
      expect(tax_rows.size).to eq(1)
      expect(tax_rows.first).to have_attributes(organization_id: demo_org.id, outcome: "denied", event_category: "security")
      expect(tax_rows.first.metadata).to include("channel" => "tax_portal_invite", "recipient_domain" => "client.example")
      expect(tax_rows.first.metadata.to_json).not_to include("taxpayer@client.example")
    end

    it "holds a standalone tax_only login in a demo organization to the allow-list" do
      standalone = create(:user, organization: demo_org, company: nil, role: :tax_only)
      expect(DemoOutbound.permit?(company: nil, user: standalone, email: "real@client.example", channel: "user_invite_email")).to be(false)
      expect(DemoOutbound.permit?(company: nil, user: standalone, email: "allowed@demo.example", channel: "user_invite_email")).to be(true)
    end

    it "treats any company in a demo organization as a demo for contact addresses" do
      expect(DemoOutbound.contact_email_allowed?(demo_org_company, "real@client.com")).to be(false)
      expect(DemoOutbound.contact_email_allowed?(demo_org_company, "allowed@demo.example")).to be(true)
      expect(DemoOutbound.contact_email_allowed?(company, "real@client.com")).to be(true)
    end

    it "attributes a Tax refusal to the acting user and records the recipient login separately" do
      recipient = create(:user, organization: demo_org, company: nil, role: :tax_only)
      Current.set(user: super_admin) do
        expect(DemoOutbound.permit?(company: nil, organization: demo_org, user: recipient, email: "taxpayer@client.example",
          channel: "tax_portal_invite")).to be(false)
      end
      row = TenantScope.as_tax_system(reason: "Read spec Tax audit", actor: "spec") do
        TaxAuditLog.where(action: "outbound#recipient_refused").last
      end
      expect(row).to have_attributes(actor_user_id: super_admin.id, actor_type: "staff")
      expect(row.metadata).to include("user_id" => recipient.id)
    end

    it "refuses inviting a login in a demo organization at an address off the allow-list with organization copy" do
      user = create(:user, organization: demo_org, company: demo_org_company, role: :manager, email: "real@client.example",
        clerk_id: "pending_#{SecureRandom.uuid}", invitation_status: "pending")
      clerk = instance_double(ClerkInvitationService, configured?: true)
      expect(clerk).not_to receive(:create_invitation)
      result = PayrollInvitation.new(clerk: clerk).send_invite(user, redirect_url: "https://app.example/accept", actor: super_admin)
      expect(result).to include(
        success: false,
        refused: :recipient_not_allowed,
        error: Organization::DEMO_RECIPIENT_REFUSED_MESSAGE
      )
      expect(result[:error]).to eq("This email address can't be used for this organization.")
    end

    it "auto-approves a staff-typed first org admin email when creating a demo organization while keeping untyped outbound blocked" do
      clerk = instance_double(ClerkInvitationService, configured?: true)
      allow(ClerkInvitationService).to receive(:new).and_return(clerk)
      expect(clerk).to receive(:create_invitation).with(hash_including(email: "demo-owner@external.example"))
        .and_return({ success: true, invitation_id: "inv_demo_org_1", url: "https://clerk.example/accept/1" })
      allow(UserInviteEmailService).to receive(:configured?).and_return(true)
      allow(SendUserInviteEmailJob).to receive(:perform_later).and_return(true)

      post "/api/v1/admin/organizations", params: {
        organization: {
          name: "Tax Sandbox Demo",
          primary_company_name: "Tax Sandbox Primary",
          demo: true,
          admin: { email: "demo-owner@external.example", name: "Sandbox Owner" }
        }
      }, headers: sign_in(super_admin), as: :json

      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["invitation_delivery_status"]).to eq("queued")
      demo = Organization.find_by!(name: "Tax Sandbox Demo")
      expect(DemoOutbound.organization_listed?(demo, "demo-owner@external.example")).to be(true)
      expect(DemoOutbound.organization_permit?(organization: demo, email: "demo-owner@external.example", channel: "user_invite_email")).to be(true)
      expect(DemoOutbound.organization_permit?(organization: demo, email: "untyped-auto@external.example", channel: "payroll_reminder")).to be(false)
    end

    it "auto-approves a previously failed demo org admin email on resend_invitation" do
      failed_admin = create(
        :user,
        organization: demo_org,
        company: demo_org_company,
        role: :org_admin,
        email: "retry-admin@external.example",
        clerk_id: "pending_#{SecureRandom.uuid}",
        invitation_status: "pending",
        invite_email_status: "refused"
      )
      clerk = instance_double(ClerkInvitationService, configured?: true)
      allow(ClerkInvitationService).to receive(:new).and_return(clerk)
      expect(clerk).to receive(:create_invitation).with(hash_including(email: "retry-admin@external.example", ignore_existing: true))
        .and_return({ success: true, invitation_id: "inv_retry_1", url: "https://clerk.example/accept/retry" })
      allow(UserInviteEmailService).to receive(:configured?).and_return(true)
      allow(SendUserInviteEmailJob).to receive(:perform_later).and_return(true)

      post "/api/v1/admin/organizations/#{demo_org.id}/admin_users/#{failed_admin.id}/resend_invitation",
        headers: sign_in(super_admin), as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["invitation_delivery_status"]).to eq("queued")
      expect(DemoOutbound.organization_listed?(demo_org, "retry-admin@external.example")).to be(true)
    end

    it "auto-approves a staff-typed tax_only invite email inside a demo organization" do
      demo_org.update!(primary_company: demo_org_company)
      result = TaxStaffAccess::GrantService.new(
        actor: super_admin,
        session_claims: { "sub" => super_admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
      ).invite_tax_only!(
        organization_id: demo_org.id,
        email: "tax-prep@external.example",
        name: "Demo Preparer",
        tax_role: "employee",
        tax_user_id: 90123
      )
      expect(result.user.email).to eq("tax-prep@external.example")
      expect(DemoOutbound.organization_listed?(demo_org, "tax-prep@external.example")).to be(true)
      expect(DemoOutbound.permit?(company: nil, organization: demo_org, user: result.user, email: "tax-prep@external.example", channel: "user_invite_email")).to be(true)
    end

    it "keeps demo-company client/supervisor lists strictly per company inside a demo organization so removal cuts off access" do
      demo_a = create_demo_company(organization: demo_org, name: "Demo Client A", fixture_key: "demo-org-client-a")
      demo_b = create_demo_company(organization: demo_org, name: "Demo Client B", fixture_key: "demo-org-client-b")
      demo_org.update!(primary_company: demo_org_company)
      demo_admin = create(:user, organization: demo_org, company: demo_org_company, role: :org_admin, clerk_id: "user_demo_org_a")

      post "/api/v1/admin/users",
        params: { user: { email: "client-a@external.example", name: "Client A", role: "client", company_ids: [ demo_a.id ] } },
        headers: sign_in(demo_admin), as: :json
      expect(response).to have_http_status(:created), response.body

      client_user = User.find_by!(email: "client-a@external.example")
      # Company-only approval, NOT org-wide approval.
      expect(DemoOutbound.organization_listed?(demo_org, "client-a@external.example")).to be(false)
      expect(DemoOutbound.listed?(demo_a, "client-a@external.example")).to be(true)
      expect(DemoOutbound.listed?(demo_b, "client-a@external.example")).to be(false)
      expect(DemoOutbound.permit?(company: demo_a, email: "client-a@external.example", channel: "portal_notification")).to be(true)
      expect(DemoOutbound.permit?(company: demo_b, email: "client-a@external.example", channel: "portal_notification")).to be(false)

      # Removing from demo_a immediately cuts off login and outbound email.
      approval = TenantScope.with_company(demo_a.id) { DemoEmailApproval.find_by!(company_id: demo_a.id, email: "client-a@external.example") }
      DemoAccess.remove!(company: demo_a, approval_id: approval.id, actor: demo_admin)
      expect(User.find(client_user.id).payroll_access_allowed?).to be(false)
      expect(DemoOutbound.permit?(company: demo_a, email: "client-a@external.example", channel: "portal_notification", user: client_user)).to be(false)
    end
  end
end
