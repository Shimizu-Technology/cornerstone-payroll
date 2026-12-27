# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

RSpec.describe UserInviteEmailService do
  include ActiveSupport::Testing::TimeHelpers

  let(:user) { create(:user, role: "client", email: "owner+invite@client.example") }
  let(:logged) { [] }

  around do |example|
    saved = ENV.to_h.slice("RESEND_API_KEY", "RESEND_FROM_EMAIL")
    ENV.update("RESEND_API_KEY" => "re_test_synthetic", "RESEND_FROM_EMAIL" => "payroll@mail.example")
    example.run
  ensure
    %w[RESEND_API_KEY RESEND_FROM_EMAIL].each { |key| ENV[key] = saved[key] }
  end

  before do
    allow(StagingOutboundPolicy).to receive(:staging?).and_return(false)
    allow(Rails.logger).to receive(:info) { |line| logged << line }
    allow(Rails.logger).to receive(:error) { |line| logged << line }
  end

  # Clerk's invitation URL: accepting it forwards to the app's /login with
  # __clerk_ticket, which the embedded Clerk widget needs on an invite-only
  # instance.
  let(:invitation_url) { "https://clerk.payroll.example.test/v1/tickets/accept?ticket=tk_synthetic_123" }

  it "links to the Clerk invitation, ticket included, and sends nothing without one" do
    sent = []
    allow(StagingMailTransport).to receive(:deliver) { |payload| sent << payload && { "id" => "em_1" } }

    expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: invitation_url)).to be(true)
    html = sent.sole.fetch(:html)
    expect(html).to include(%(href="#{CGI.escapeHTML(invitation_url)}"))
    expect(html).to include("ticket=tk_synthetic_123")
    expect(html).not_to match(%r{href="[^"]*/login"})
    expect(html).to include("set up your sign-in for")
    expect(html).not_to include("Choose")
    expect(html).not_to include("Sign up")

    [ nil, "", "/login", "javascript:alert(1)" ].each do |url|
      expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: url)).to be(false)
    end
    expect(sent.size).to eq(1)
  end

  it "logs the recipient's domain only, whether the email sends or fails" do
    allow(StagingMailTransport).to receive(:deliver).and_return({ "id" => "em_1" })
    expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: invitation_url)).to be(true)

    allow(StagingMailTransport).to receive(:deliver).and_raise(StandardError, "rejected #{user.email}")
    expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: invitation_url)).to be(false)

    expect(logged.join).to include("***@client.example")
    expect(logged.join).not_to include("owner+invite")
  end

  it "skips without a mail transport, says so in the log and on the user, and records each later outcome" do
    ENV.delete("RESEND_API_KEY")
    allow(StagingMailTransport).to receive(:deliver)

    expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: invitation_url)).to eq(:skipped)
    expect(StagingMailTransport).not_to have_received(:deliver)
    expect(user.reload.invite_email_status).to eq("skipped")
    expect(logged.join).to include("Skipped user_id=#{user.id}")

    ENV["RESEND_API_KEY"] = "re_test_synthetic"
    allow(StagingMailTransport).to receive(:deliver).and_raise(StandardError, "synthetic outage")
    expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: invitation_url)).to be(false)
    expect(user.reload.invite_email_status).to eq("failed")

    allow(StagingMailTransport).to receive(:deliver).and_return({ "id" => "em_2" })
    expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: invitation_url)).to be(true)
    expect(user.reload.invite_email_status).to eq("sent")
  end

  it "records a local copy's captured mail as captured, not sent" do
    allow(StagingMailTransport).to receive(:deliver).and_return({ "id" => "local-synthetic", "local_captured" => true })

    expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: invitation_url)).to eq(:captured)
    expect(user.reload.invite_email_status).to eq("captured")
  end

  it "saves the outcome only while the user still holds the invitation it was for" do
    user.update_columns(clerk_invitation_id: "inv_current", invite_email_status: "sent")
    allow(StagingMailTransport).to receive(:deliver).and_raise(StandardError, "synthetic outage")

    expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: invitation_url, clerk_invitation_id: "inv_stale")).to be(false)
    expect(user.reload.invite_email_status).to eq("sent")
    expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: invitation_url, clerk_invitation_id: "inv_current")).to be(false)
    expect(user.reload.invite_email_status).to eq("failed")
  end

  it "logs the Resend message id returned by Resend::Emails.send and sends the Idempotency-Key header" do
    saved_key = Resend.api_key
    Resend.api_key = "re_test_synthetic"
    expected_key = described_class.idempotency_key(user: user, invitation_url: invitation_url)
    stub_request(:post, "https://api.resend.com/emails")
      .with(headers: { "Idempotency-Key" => expected_key })
      .to_return(status: 200, body: { id: "49a3999c-0ce1-4ea6-ab68-afcd6dc2e794" }.to_json,
        headers: { "Content-Type" => "application/json" })

    expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: invitation_url)).to be(true)
    expect(logged.join).to include("id=49a3999c-0ce1-4ea6-ab68-afcd6dc2e794")
  ensure
    Resend.api_key = saved_key
  end

  it "derives the same idempotency key on retry and different keys when the invite is regenerated" do
    user.update_columns(
      clerk_invitation_id: "inv_1",
      invite_nonce_digest: Digest::SHA256.hexdigest("nonce-1")
    )
    keys = []
    allow(StagingMailTransport).to receive(:deliver) do |_payload, options: {}|
      keys << options.fetch(:idempotency_key)
      { "id" => "em_idem" }
    end

    travel_to(Time.utc(2026, 12, 6, 8, 0, 0)) do
      expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: invitation_url, clerk_invitation_id: "inv_1")).to be(true)
    end
    travel_to(Time.utc(2026, 12, 6, 15, 0, 0)) do
      expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: invitation_url, clerk_invitation_id: "inv_1")).to be(true)
    end

    expect(keys.first).to eq(keys.second)
    expect(keys.first).to start_with(described_class::IDEMPOTENCY_KEY_PREFIX)

    regenerated_url = "https://clerk.payroll.example.test/v1/tickets/accept?ticket=tk_synthetic_456"
    user.update_columns(
      clerk_invitation_id: "inv_2",
      invite_nonce_digest: Digest::SHA256.hexdigest("nonce-2")
    )
    expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: regenerated_url, clerk_invitation_id: "inv_2")).to be(true)
    expect(keys.third).not_to eq(keys.first)

    # Even changing only the nonce digest produces a distinct key.
    user.update_columns(invite_nonce_digest: Digest::SHA256.hexdigest("nonce-3"))
    expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: regenerated_url, clerk_invitation_id: "inv_2")).to be(true)
    expect(keys.fourth).not_to eq(keys.third)
  end

  it "names the business, the firm and what a client can do, escaped" do
    sent = []
    allow(StagingMailTransport).to receive(:deliver) { |payload| sent << payload && { "id" => "em_client" } }
    firm = create(:organization, name: "Tasa <b>Bookkeeping</b>")
    business = create(:company, organization: firm, name: "Harbor & Finch <Kitchen>", client_payroll_approval_required: true)
    inviter = create(:user, role: "admin", organization: firm, company: business, name: "Ana <i>Admin</i>")
    manager = create(:user, :with_client_assignment, role: "client", client_access_level: "manager", organization: firm, company: business,
      email: "cm@client.example")
    viewer = create(:user, :with_client_assignment, role: "client", client_access_level: "viewer", organization: firm, company: business,
      email: "cv@client.example")

    expect(described_class.send_invite(user: manager, invited_by: inviter, invitation_url: invitation_url)).to be(true)
    payload = sent.sole
    expect(payload[:subject]).to eq("Tasa <b>Bookkeeping</b> invited you to Harbor & Finch <Kitchen> on Cornerstone Payroll")
    html = payload[:html]
    expect(html).to include("You're invited to<br>Harbor &amp; Finch &lt;Kitchen&gt;")
    expect(html).to include("Ana &lt;i&gt;Admin&lt;/i&gt; at Tasa &lt;b&gt;Bookkeeping&lt;/b&gt; added you to Harbor &amp; Finch &lt;Kitchen&gt;. " \
      "You can send payroll files and approve payroll.")
    # Two-step sign-in is off here, so the email doesn't promise a code.
    expect(html).to include("You'll choose a password.")
    expect(html).not_to include("texted code")
    expect(html).not_to include("text you")
    expect(html).to include("Set up my sign-in")
    expect(html).not_to include("<b>Bookkeeping</b>")
    expect(html).not_to include("<Kitchen>")

    sent.clear
    expect(described_class.send_invite(user: viewer, invited_by: inviter, invitation_url: invitation_url)).to be(true)
    expect(sent.sole[:html]).to include("You can look at payroll, but you can&#39;t change anything.")
  end

  it "names both second steps sign-in accepts when two-step sign-in is required" do
    sent = []
    allow(StagingMailTransport).to receive(:deliver) { |payload| sent << payload && { "id" => "em_mfa" } }
    allow(MfaPolicy).to receive(:required_for?).and_call_original
    allow(MfaPolicy).to receive(:required_for?).with(user: user).and_return(true)

    expect(described_class.send_invite(user: user, invited_by: nil, invitation_url: invitation_url)).to be(true)
    html = sent.sole[:html]
    expect(html).to include("your mobile number for a texted code, or an authenticator app")
    expect(html).not_to include("we text you a code each time")
  end

  it "mentions approving only where every business asks clients to approve payroll" do
    sent = []
    allow(StagingMailTransport).to receive(:deliver) { |payload| sent << payload && { "id" => "em_approval" } }
    firm = create(:organization, name: "Tasa Bookkeeping")
    approves = create(:company, organization: firm, name: "Harbor Finch Kitchen", client_payroll_approval_required: true)
    no_approval = create(:company, organization: firm, name: "Coral Path Bakery", client_payroll_approval_required: false)

    off = create(:user, :with_client_assignment, role: "client", organization: firm, company: no_approval, email: "off@client.example")
    expect(described_class.send_invite(user: off, invited_by: nil, invitation_url: invitation_url)).to be(true)
    expect(sent.last[:html]).to include("You can send payroll files and messages.")
    expect(sent.last[:html]).not_to include("approve")

    mixed = create(:user, :with_client_assignment, role: "client", organization: firm, company: approves, email: "mixed@client.example")
    CompanyAssignment.create!(user: mixed, company: no_approval)
    expect(described_class.send_invite(user: mixed, invited_by: nil, invitation_url: invitation_url)).to be(true)
    expect(sent.last[:html]).not_to include("approve")

    no_approval.update!(client_payroll_approval_required: true)
    expect(described_class.send_invite(user: mixed.reload, invited_by: nil, invitation_url: invitation_url)).to be(true)
    expect(sent.last[:html]).to include("You can send payroll files and approve payroll.")
  end

  it "names only the firm when a client login is for more than one business" do
    sent = []
    allow(StagingMailTransport).to receive(:deliver) { |payload| sent << payload && { "id" => "em_client_many" } }
    firm = create(:organization, name: "Tasa Bookkeeping")
    first = create(:company, organization: firm, name: "Harbor Finch Kitchen")
    second = create(:company, organization: firm, name: "Harbor Finch Market")
    client = create(:user, :with_client_assignment, role: "client", organization: firm, company: first, email: "two@client.example")
    CompanyAssignment.create!(user: client, company: second)

    expect(described_class.send_invite(user: client, invited_by: nil, invitation_url: invitation_url)).to be(true)
    expect(sent.sole[:subject]).to eq("Tasa Bookkeeping invited you to Cornerstone Payroll")
    expect(sent.sole[:html]).to include("Someone at Tasa Bookkeeping added you.")
    expect(sent.sole[:html]).not_to include("Harbor Finch")
  end

  it "uses humanized staff role labels in the invite copy" do
    sent = []
    allow(StagingMailTransport).to receive(:deliver) { |payload| sent << payload && { "id" => "em_role" } }

    cases = [
      [ create(:user, role: "super_admin", email: "sa@staff.example"), "Super Admin" ],
      [ create(:user, role: "org_admin", email: "oa@staff.example"), "Organization Admin" ],
      [ create(:user, role: "accountant", email: "acct@staff.example"), "Accountant" ],
      [ create(:user, role: "manager", email: "mgr@staff.example"), "Manager" ]
    ]

    cases.each do |invited_user, expected_label|
      sent.clear
      expect(described_class.send_invite(user: invited_user, invited_by: nil, invitation_url: invitation_url)).to be(true)
      html = sent.sole.fetch(:html)
      expect(html).to include(%(as <strong style="color: #111827;">#{expected_label}</strong>.))
      expect(html).not_to include("Super_admin")
      expect(html).not_to include("Org_admin")
    end
  end

  it "sends dedicated Cornerstone Tax staff setup + MFA copy for tax_only users while keeping Payroll emails untouched" do
    saved_env = ENV.to_h.slice("TAX_STAFF_ENTRANCE_URL", "TAX_STAFF_ALLOWED_ORIGINS")
    ENV["TAX_STAFF_ALLOWED_ORIGINS"] = "https://tax.example.test"
    ENV["TAX_STAFF_ENTRANCE_URL"] = "https://tax.example.test/staff/sign-in"
    sent = []
    allow(StagingMailTransport).to receive(:deliver) { |payload| sent << payload && { "id" => "em_tax_only" } }

    tax_only_user = create(:user, role: "tax_only", email: "tax-invite@staff.example",
      company: create(:company, organization: create(:organization, tax_staff_shared_login_enabled: true)))
    TenantScope.as_system(reason: "Create active grant for tax_only invite email test") do
      TaxStaffAccessGrant.create!(
        organization: tax_only_user.organization,
        user: tax_only_user,
        tax_role: "admin",
        status: "active",
        granted_at: Time.current
      )
    end

    expect(described_class.send_invite(user: tax_only_user, invited_by: nil, invitation_url: invitation_url)).to be(true)
    payload = sent.sole
    expect(payload[:subject]).to eq("You're invited to Cornerstone Tax Staff Access")
    expect(payload[:html]).to include(%(href="#{CGI.escapeHTML(invitation_url)}"))
    expect(payload[:html]).to include("Cornerstone Tax Staff (Admin)")
    expect(payload[:html]).to include("two-step sign-in (MFA)")
    expect(payload[:html]).to include("Cornerstone Tax staff entrance")
    expect(payload[:html]).to include("https://tax.example.test/staff/sign-in")
    expect(payload[:html]).to include("does not open the Payroll console")

    # Payroll staff invites keep the original Cornerstone Payroll subject & copy.
    sent.clear
    staff_user = create(:user, role: "accountant", email: "acct-invite@staff.example")
    expect(described_class.send_invite(user: staff_user, invited_by: nil, invitation_url: invitation_url)).to be(true)
    expect(sent.sole[:subject]).to eq("You're invited to Cornerstone Payroll")
    expect(sent.sole[:html]).not_to include("Cornerstone Tax staff entrance")
  ensure
    %w[TAX_STAFF_ENTRANCE_URL TAX_STAFF_ALLOWED_ORIGINS].each { |key| ENV[key] = saved_env[key] }
  end

  describe "Tax-only entrance copy across the move to native Tax" do
    let(:sent) { [] }
    let(:organization) { create(:organization, tax_staff_shared_login_enabled: true) }
    let(:tax_only_user) do
      create(:user, role: "tax_only", email: "tax-move@staff.example", company: create(:company, organization: organization))
    end

    around do |example|
      saved = ENV.to_h.slice("TAX_STAFF_ENTRANCE_URL", "TAX_STAFF_ALLOWED_ORIGINS", "FRONTEND_URL")
      ENV.delete("TAX_STAFF_ALLOWED_ORIGINS")
      ENV["TAX_STAFF_ENTRANCE_URL"] = "https://tax.example.test/staff/sign-in"
      ENV["FRONTEND_URL"] = "https://payroll.example.test/app"
      example.run
    ensure
      %w[TAX_STAFF_ENTRANCE_URL TAX_STAFF_ALLOWED_ORIGINS FRONTEND_URL].each { |key| ENV[key] = saved[key] }
    end

    before do
      allow(StagingMailTransport).to receive(:deliver) { |payload| sent << payload && { "id" => "em_tax_move" } }
    end

    def tax_workspace_on!
      TenantScope.as_system(reason: "Spec Tax workspace switch") do
        OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY,
          turned_on_at: Time.current)
      end
    end

    def invite_html
      sent.clear
      expect(described_class.send_invite(user: tax_only_user, invited_by: nil, invitation_url: invitation_url)).to be(true)
      sent.sole.fetch(:html)
    end

    it "keeps the legacy staff entrance while shared login is on, even with the workspace open before the switchover" do
      tax_workspace_on!
      html = invite_html
      expect(html).to include("Cornerstone Tax staff entrance</strong>:")
      expect(html).to include("https://tax.example.test/staff/sign-in")
      expect(html).to include("then sign in at the Cornerstone Tax staff entrance.")
      expect(html).not_to include("https://payroll.example.test/tax")
    end

    it "points at Payroll's own Tax workspace once the native master and workspace are on" do
      native_clock_master_on!(organization)
      tax_workspace_on!
      html = invite_html
      expect(html).not_to include("https://tax.example.test")
      expect(html).not_to include("Cornerstone Tax staff entrance")
      expect(html).to include(%(and open <strong style="color: #111827;">Tax</strong>:))
      expect(html).to include(%(href="https://payroll.example.test/tax"))
      expect(html).to include("then sign in to Cornerstone Payroll and open Tax.")
    end

    it "uses administrator guidance when the native master is on but the workspace switch is closed" do
      native_clock_master_on!(organization)
      html = invite_html
      expect(html).not_to include("https://tax.example.test")
      expect(html).not_to include("https://payroll.example.test/tax")
      expect(html).not_to include("Cornerstone Tax staff entrance")
      expect(html).to include("firm administrator</strong> where to sign in for your approved Tax practice work.")
      expect(html).to include("then ask your firm administrator where to sign in for Tax work.")
    end

    it "points at the Tax workspace after shared login is retired, in words when FRONTEND_URL isn't usable" do
      TenantScope.as_system(reason: "Spec retire shared login") { organization.update!(tax_staff_shared_login_enabled: false) }
      tax_workspace_on!
      [ "", "https://payroll..example.test/app", "https://payroll.-invalid.example.test/app" ].each do |bad_origin|
        ENV["FRONTEND_URL"] = bad_origin
        html = invite_html
        expect(html).not_to include("https://tax.example.test")
        expect(html).not_to include("/tax\"")
        expect(html).to include("open <strong style=\"color: #111827;\">Tax</strong> to access your approved Tax practice work.")
      end
    end

    it "keeps the legacy no-link copy while shared login is on but no entrance URL is configured" do
      ENV.delete("TAX_STAFF_ENTRANCE_URL")
      html = invite_html
      expect(html).to include("<strong style=\"color: #111827;\">Cornerstone Tax staff entrance</strong> to access your approved Tax practice work.")
      expect(html).to include("then sign in at the Cornerstone Tax staff entrance.")
      expect(html).not_to include("https://payroll.example.test/tax")
    end

    it "sends staff to their firm administrator, never the retired entrance, when shared login is retired and native Tax isn't on" do
      TenantScope.as_system(reason: "Spec retire shared login") { organization.update!(tax_staff_shared_login_enabled: false) }
      html = invite_html
      expect(html).not_to include("https://tax.example.test")
      expect(html).not_to include("https://payroll.example.test/tax")
      expect(html).not_to include("Cornerstone Tax staff entrance")
      expect(html).to include("firm administrator</strong> where to sign in for your approved Tax practice work.")
      expect(html).to include("then ask your firm administrator where to sign in for Tax work.")
    end

    it "resolves the destination once per invitation" do
      native_clock_master_on!(organization)
      tax_workspace_on!
      expect(TaxStaffAccess::EntranceUrl).to receive(:native_workspace_on?).once.and_call_original
      expect(TaxStaffAccess::EntranceUrl).to receive(:legacy_entrance_open?).once.and_call_original
      html = invite_html
      expect(html).to include(%(href="https://payroll.example.test/tax"))
      expect(html).to include("then sign in to Cornerstone Payroll and open Tax.")
    end
  end
end
