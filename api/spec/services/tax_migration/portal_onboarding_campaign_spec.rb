# frozen_string_literal: true

require "rails_helper"

# p4.06 (#998): the migrated clients' Tax Client Portal onboarding campaign.
# A dry run only counts; a send converts each staged, tokenless self link in
# place (never a second link, never matched by email) and emails it. Demo
# organizations reach only allow-listed addresses, and a live organization
# needs counsel clearance plus an explicit confirmation. Sending also needs
# the organization released from the Tax email hold (#1313); each example
# releases its own organization unless it tests the hold.
RSpec.describe TaxMigration::PortalOnboardingCampaign do
  include TaxPracticeRequestHelpers

  let(:portal_domain) { "portal-campaign.example.test" }
  let(:organization) { create(:organization, portal_host_label: "campaign-firm") }
  let(:tax_admin) { create(:user, organization: organization, company: nil, role: :tax_only) }
  let(:sent) { [] }

  around do |example|
    previous = %w[TAX_PORTAL_BASE_DOMAIN DEMO_EMAIL_ALLOWLIST TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS].to_h { |key| [ key, ENV.fetch(key, nil) ] }
    ENV["TAX_PORTAL_BASE_DOMAIN"] = portal_domain
    ENV["DEMO_EMAIL_ALLOWLIST"] = "allowed.client@example.org"
    TaxPortalOriginRegistry.invalidate!
    example.run
  ensure
    previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    TaxPortalOriginRegistry.invalidate!
  end

  before do |example|
    ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = (organization.id.to_s unless example.metadata[:tax_email_held])
    RlsDatabase.reset_isolated_runtime_cache!
    allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
    allow(StagingMailTransport).to receive(:deliver) do |payload, **|
      sent << payload
      { "id" => "msg_#{sent.size}" }
    end
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def setup_firm!(org = organization, clearance: true)
    tax_grant!(tax_admin, org, tax_role: "admin")
    TenantScope.as_system(reason: "Spec client portal switch and clearance") do
      OrganizationModuleSwitch.create!(organization: org, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY, turned_on_at: Time.current)
      if clearance && !org.demo?
        OrganizationComplianceClearance.create!(organization: org, kind: "tax_practice_counsel", granted_by: tax_admin,
          granted_at: Time.current, reason: "Counsel memo")
      end
    end
    TaxPortalOriginRegistry.invalidate!
  end

  # A staged legacy portal login, as LegacyUsers#stage_clients! leaves it.
  def staged!(email, org = organization)
    client = as_tax_staff(org) { TaxClient.create!(organization: org, first_name: "Sample", last_name: "Client", email: email) }
    TenantScope.as_tax_system(reason: "Stage a legacy portal login", actor: "spec", organization_id: org.id) do
      TaxClientAccountLink.create!(organization: org, tax_client: client, relationship: "self", authorization_basis: "self",
        status: "invited", invited_email: email)
    end
  end

  def links(org = organization)
    as_tax_staff(org) { TaxClientAccountLink.for_organization(org).order(:id).to_a }
  end

  def campaign(**options)
    described_class.new(organization: organization, actor: tax_admin, **options)
  end

  it "counts staged links on a dry run without changing a link, sending, or auditing" do
    setup_firm!
    staged!("first.client@example.org")
    staged!("second.client@example.org")
    before_links = links.map(&:attributes)
    before_audit = tax_audit_entries.size

    report = campaign.run!

    expect(report.dry_run).to be(true)
    expect(report.email_held).to be(false)
    expect(report.counts).to eq("ready" => 2, "staged" => 2)
    expect(report.preview).to eq(links.map { |link| { link_id: link.id, tax_client_id: link.tax_client_id, outcome: "ready" } })
    expect(report.to_h.to_json).not_to include("@example.org")
    expect(links.map(&:attributes)).to eq(before_links)
    expect(sent).to be_empty
    expect(tax_audit_entries.size).to eq(before_audit)
  end

  it "converts each staged link in place, emails the invite, and audits counts only" do
    setup_firm!
    first = staged!("first.client@example.org")
    second = staged!("second.client@example.org")
    active = as_tax_staff(organization) do
      TaxClientAccountLink.create!(organization: organization, tax_client: TaxClient.find(first.tax_client_id), relationship: "spouse",
        authorization_basis: "joint_return_spouse", status: "invited", invite_token_digest: "b" * 64, invite_expires_at: 3.days.from_now,
        invited_email: "spouse@example.org")
    end

    report = campaign(dry_run: false, confirm_live_onboarding: true).run!

    expect(report.counts).to eq("email_sent" => 2, "invited" => 2, "staged" => 2)
    expect(report.preview).to eq([
      { link_id: first.id, tax_client_id: first.tax_client_id, outcome: "invited", delivery: "sent" },
      { link_id: second.id, tax_client_id: second.tax_client_id, outcome: "invited", delivery: "sent" }
    ])
    after = links
    expect(after.map(&:id)).to eq([ first.id, second.id, active.id ])
    converted = after.first(2)
    expect(converted).to all(have_attributes(status: "invited", relationship: "self", invited_by_id: tax_admin.id))
    expect(converted.map(&:invite_token_digest)).to all(match(/\A\h{64}\z/))
    expect(converted.map(&:invite_expires_at)).to all(be > Time.current)
    expect(after.last.invite_token_digest).to eq("b" * 64)

    expect(sent.flat_map { |payload| Array(payload[:to]) }).to eq(%w[first.client@example.org second.client@example.org])
    expect(sent.first[:text]).to include("https://campaign-firm.portal.#{portal_domain}/invite#token=")
    expect(sent.first[:subject]).to include(organization.name)

    entries = tax_audit_entries
    per_link = entries.select { |entry| entry.action == described_class::LINK_ACTION }
    expect(per_link.map(&:resource_id)).to eq([ first.id.to_s, second.id.to_s ])
    summary = entries.find { |entry| entry.action == described_class::ACTION }
    expect(summary).to have_attributes(outcome: "success", actor_user_id: tax_admin.id)
    expect(summary.metadata).to include("counts" => report.counts)
    expect(entries.map { |entry| entry.metadata.to_json }.join).not_to include("@example.org", "token=")

    # A rerun finds nothing left to stage: each link was converted once.
    expect(campaign(dry_run: false, confirm_live_onboarding: true).run!.counts).to eq("staged" => 0)
    expect(links.size).to eq(3)
  end

  it "names each link whose invitation email failed during a partial mail outage, with no address or token" do
    setup_firm!
    delivered = staged!("first.client@example.org")
    undelivered = staged!("second.client@example.org")
    allow(StagingMailTransport).to receive(:deliver) do |payload, **|
      raise Timeout::Error if Array(payload[:to]).include?("second.client@example.org")

      sent << payload
      { "id" => "msg_#{sent.size}" }
    end

    report = campaign(dry_run: false, confirm_live_onboarding: true).run!

    expect(report.counts).to eq("email_failed" => 1, "email_sent" => 1, "invited" => 2, "staged" => 2)
    expect(report.preview).to eq([
      { link_id: delivered.id, tax_client_id: delivered.tax_client_id, outcome: "invited", delivery: "sent" },
      { link_id: undelivered.id, tax_client_id: undelivered.tax_client_id, outcome: "email_failed", delivery: "failed" }
    ])
    expect(report.to_h.to_json).not_to include("@example.org", "token")
    # The invitation stands; staff resend it from the client's Portal Access page.
    expect(links.find { |link| link.id == undelivered.id }.invite_token_digest).to be_present
  end

  it "still emails and reports an invitation already committed when a later link raises" do
    setup_firm!
    committed = staged!("first.client@example.org")
    broken = staged!("second.client@example.org")
    allow(TaxPortal::StaffPortalAccessService).to receive(:new).and_wrap_original do |original, **arguments|
      service = original.call(**arguments)
      if arguments[:tax_client].id == broken.tax_client_id
        allow(service).to receive(:invite).and_raise(ActiveRecord::QueryCanceled, "canceling statement due to statement timeout")
      end
      service
    end

    report = campaign(dry_run: false, confirm_live_onboarding: true).run!

    expect(report.counts).to eq("email_sent" => 1, "invite_failed" => 1, "invited" => 1, "staged" => 2)
    expect(report.preview).to eq([
      { link_id: committed.id, tax_client_id: committed.tax_client_id, outcome: "invited", delivery: "sent" },
      { link_id: broken.id, tax_client_id: broken.tax_client_id, outcome: "invite_failed" }
    ])
    expect(sent.flat_map { |payload| Array(payload[:to]) }).to eq(%w[first.client@example.org])
    expect(links.find { |link| link.id == committed.id }.invite_token_digest).to be_present
    # The failed link is still staged, so a rerun picks it up.
    expect(links.find { |link| link.id == broken.id }).to have_attributes(invite_token_digest: nil, invite_expires_at: nil)
    summary = tax_audit_entries.find { |entry| entry.action == described_class::ACTION }
    expect(summary.metadata).to include("counts" => report.counts)
  end

  it "skips a staged link with no email and keeps going when one invitation is refused" do
    setup_firm!
    no_email = TenantScope.as_tax_system(reason: "Stage a legacy portal login", actor: "spec", organization_id: organization.id) do
      client = TaxClient.create!(organization: organization, first_name: "No", last_name: "Email")
      TaxClientAccountLink.create!(organization: organization, tax_client: client, relationship: "self", authorization_basis: "self",
        status: "invited", invited_email: nil)
    end
    archived = staged!("archived.client@example.org")
    as_tax_staff(organization) { TaxClient.find(archived.tax_client_id).update!(archived_at: Time.current, archived_by: tax_admin) }
    good = staged!("good.client@example.org")

    report = campaign(dry_run: false, confirm_live_onboarding: true).run!

    expect(report.counts).to eq("email_sent" => 1, "invite_refused" => 1, "invited" => 1, "no_email" => 1, "staged" => 3)
    expect(report.preview.to_h { |row| [ row[:link_id], row[:outcome] ] })
      .to eq(no_email.id => "no_email", archived.id => "invite_refused", good.id => "invited")
    expect(links.find { |link| link.id == archived.id }.invite_token_digest).to be_nil
    expect(sent.flat_map { |payload| Array(payload[:to]) }).to eq(%w[good.client@example.org])
  end

  describe "in a demo organization" do
    let(:organization) { create(:organization, demo: true, portal_host_label: "campaign-demo") }

    it "invites only allow-listed addresses and audits each refusal" do
      setup_firm!
      allowed = staged!("allowed.client@example.org")
      refused = staged!("real.person@example.org")

      dry = campaign.run!
      expect(dry.counts).to eq("ready" => 1, "recipient_refused" => 1, "staged" => 2)
      expect(tax_audit_entries.select { |entry| entry.action == "outbound#recipient_refused" }).to be_empty

      report = campaign(dry_run: false).run!

      expect(report.counts).to eq("email_sent" => 1, "invited" => 1, "recipient_refused" => 1, "staged" => 2)
      expect(sent.flat_map { |payload| Array(payload[:to]) }).to eq(%w[allowed.client@example.org])
      expect(links.find { |link| link.id == refused.id }).to have_attributes(invite_token_digest: nil, invite_expires_at: nil)
      expect(links.find { |link| link.id == allowed.id }.invite_token_digest).to be_present
      denial = tax_audit_entries.find { |entry| entry.action == "outbound#recipient_refused" }
      expect(denial).to have_attributes(outcome: "denied", event_category: "security")
      expect(denial.metadata.to_json).not_to include("real.person")
    end
  end

  describe "refusals" do
    it "refuses a live organization without counsel clearance or explicit confirmation" do
      setup_firm!(clearance: false)
      staged!("first.client@example.org")

      expect { campaign(dry_run: false, confirm_live_onboarding: true).run! }
        .to raise_error(TaxMigration::Refused, /tax_practice_counsel/)
      TenantScope.as_system(reason: "Spec clearance") do
        OrganizationComplianceClearance.create!(organization: organization, kind: "tax_practice_counsel", granted_by: tax_admin,
          granted_at: Time.current, reason: "Counsel memo")
      end
      expect { campaign(dry_run: false).run! }.to raise_error(TaxMigration::Refused, /confirm_live_onboarding/)
      expect { campaign(dry_run: false, confirm_live_onboarding: "true").run! }.to raise_error(TaxMigration::Refused, /confirm_live_onboarding/)
      expect(links.sole.invite_token_digest).to be_nil
      expect(sent).to be_empty
    end

    it "refuses without a portal host label, mail delivery, the client portal switch, or a Tax admin grant" do
      setup_firm!
      staged!("first.client@example.org")

      allow(PortalNotifications).to receive(:delivery_enabled?).and_return(false)
      expect { campaign(dry_run: false, confirm_live_onboarding: true).run! }.to raise_error(TaxMigration::Refused, /email delivery/)
      allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)

      allow(TaxPortalOriginRegistry).to receive(:portal_origin).and_return(nil)
      expect { campaign(dry_run: false, confirm_live_onboarding: true).run! }.to raise_error(TaxMigration::Refused, /portal host label/)
      allow(TaxPortalOriginRegistry).to receive(:portal_origin).and_call_original

      TenantScope.as_system(reason: "Spec portal off") do
        OrganizationModuleSwitch.where(organization: organization).update_all(turned_off_at: Time.current, off_reason: "Spec turn off")
      end
      expect { campaign.run! }.to raise_error(TaxMigration::Refused, /client_portal/)

      employee = create(:user, organization: organization, company: nil, role: :tax_only)
      tax_grant!(employee, organization, tax_role: "employee")
      expect { described_class.new(organization: organization, actor: employee).run! }
        .to raise_error(TaxMigration::Refused, /Tax admin grant/)
      expect(links.sole.invite_token_digest).to be_nil
    end

    it "fails closed when the isolated Tax runtime isn't ready" do
      setup_firm!
      allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "broken")

      expect { campaign.run! }.to raise_error(TaxMigration::Refused, /isolated Tax runtime/)
    end
  end

  describe "while Tax client portal email is held", :tax_email_held do
    it "still previews on a dry run and reports the hold" do
      setup_firm!
      staged!("first.client@example.org")
      before_links = links.map(&:attributes)
      before_audit = tax_audit_entries.size

      report = campaign.run!

      expect(report).to have_attributes(dry_run: true, email_held: true)
      expect(report.counts).to eq("ready" => 1, "staged" => 1)
      expect(report.to_h).to include("email_held" => true)
      expect(links.map(&:attributes)).to eq(before_links)
      expect(tax_audit_entries.size).to eq(before_audit)
    end

    it "refuses a send before converting any link, and audits the hold with no address" do
      setup_firm!
      staged!("first.client@example.org")

      expect { campaign(dry_run: false, confirm_live_onboarding: true).run! }
        .to raise_error(TaxMigration::Refused, /on hold/)

      expect(links.sole).to have_attributes(invite_token_digest: nil, invite_expires_at: nil)
      expect(sent).to be_empty
      held = tax_audit_entries.select { |entry| entry.action == "#{described_class::ACTION}#held" }
      expect(held.sole).to have_attributes(organization_id: organization.id, event_category: "security", outcome: "denied",
        actor_type: "staff", actor_user_id: tax_admin.id)
      expect(held.sole.metadata).to eq("channel" => TaxPortal::InviteEmail::CHANNEL, "reason" => "env_unset",
        "env_key" => TaxPortal::EmailHold::ENV_KEY)
      expect(tax_audit_entries.map(&:action)).not_to include(described_class::LINK_ACTION, described_class::ACTION)
      expect(tax_audit_entries.map { |entry| entry.metadata.to_json }.join).not_to include("@example.org")
    end

    it "holds an organization the list doesn't name, and every organization when the list is malformed" do
      setup_firm!
      staged!("first.client@example.org")
      other = create(:organization)

      [ other.id.to_s, "#{organization.id},", "*" ].each do |value|
        ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = value
        expect { campaign(dry_run: false, confirm_live_onboarding: true).run! }
          .to raise_error(TaxMigration::Refused, /on hold/)
      end
      expect(links.sole.invite_token_digest).to be_nil
      expect(tax_audit_entries.filter_map { |entry| entry.metadata["reason"] if entry.action.end_with?("#held") })
        .to eq(%w[organization_not_released invalid_configuration invalid_configuration])
    end

    describe "in a demo organization" do
      let(:organization) { create(:organization, demo: true, portal_host_label: "campaign-held-demo") }

      it "holds a demo organization too until it is released" do
        setup_firm!
        staged!("allowed.client@example.org")

        expect { campaign(dry_run: false).run! }.to raise_error(TaxMigration::Refused, /on hold/)
        expect(sent).to be_empty

        ENV["TAX_PORTAL_EMAIL_RELEASED_ORGANIZATION_IDS"] = organization.id.to_s
        expect(campaign(dry_run: false).run!.counts).to eq("email_sent" => 1, "invited" => 1, "staged" => 1)
      end
    end
  end
end
