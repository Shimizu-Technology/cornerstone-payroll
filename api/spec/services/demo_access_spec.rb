# frozen_string_literal: true

require "rails_helper"

# Settings → Demo access: each demo company's own approved addresses, the
# "Only allow listed addresses" switch, and the outbound guardrail that never
# emails an address found only on a demo employee or contact record.
RSpec.describe DemoAccess, :portal_notifications do
  let(:server_email) { "reviewer+manager@demo-mail.example" }
  let(:organization) { create(:organization) }
  let(:live) { create(:company, organization: organization, name: "Live Client") }
  let(:demo) { create_demo_company(organization: organization) }
  let(:other_demo) { create_demo_company(organization: organization, name: "Harbor Finch Catering", fixture_key: "harbor-finch-catering") }
  let(:admin) { create(:user, organization: organization, company: live, role: "admin", name: "Avery Admin") }
  let(:accountant) { create(:user, organization: organization, company: live, role: "accountant") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = server_email
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  def approve!(company, email, actor: admin)
    described_class.authorize_invite!(company: company, email: email, actor: actor, source: "client_invite")
  end

  describe EmailInput do
    it "keeps only the address from a pasted link or mail header" do
      expect(EmailInput.clean("mailto:shimizutechnology+hf-emp10@gmail.com")).to eq("shimizutechnology+hf-emp10@gmail.com")
      expect(EmailInput.clean("  MAILTO:Name@Example.com?subject=Hi&body=x ")).to eq("Name@Example.com")
      expect(EmailInput.clean("<name@example.com>")).to eq("name@example.com")
      expect(EmailInput.clean("<mailto:name%2Btag@example.com>")).to eq("name+tag@example.com")
      expect(EmailInput.clean("name@example.com")).to eq("name@example.com")
      expect(EmailInput.clean(nil)).to be_nil
    end

    it "takes the to field of a mailto link with no address part, and leaves nothing otherwise" do
      expect(EmailInput.clean("mailto:?to=alice%2Btag@example.org&subject=Hi")).to eq("alice+tag@example.org")
      expect(EmailInput.clean("mailto:?subject=Hi")).to eq("")
      expect(EmailInput.clean("mailto:")).to eq("")
    end
  end

  describe "listing" do
    it "lists server addresses for every demo and app addresses for their own demo only" do
      expect(DemoOutbound.listed?(demo, server_email)).to be(true)
      expect(DemoOutbound.listed?(other_demo, server_email)).to be(true)

      DemoEmailApproval.create!(company: demo, email: " Tester+One@Example.org ", source: "admin_added", created_by: admin)
      expect(DemoEmailApproval.last.email).to eq("tester+one@example.org")
      expect(DemoOutbound.listed?(demo, "TESTER+one@example.org")).to be(true)
      expect(DemoOutbound.listed?(other_demo, "tester+one@example.org")).to be(false)
      expect(DemoOutbound.listed?(live, "tester+one@example.org")).to be(false)
    end

    it "never stores an address for a live company" do
      approval = DemoEmailApproval.new(company: live, email: "someone@example.org", source: "admin_added")
      expect(approval).not_to be_valid
      expect(approval.errors[:company]).to include("must be a demo company")
    end
  end

  describe ".authorize_invite!" do
    it "approves a staff admin's invite while the switch is off and audits who, when and which demo" do
      expect(approve!(demo, "Fresh+Invite@Example.org")).to eq(:approved)

      approval = DemoEmailApproval.find_by!(company_id: demo.id)
      expect(approval).to have_attributes(email: "fresh+invite@example.org", source: "client_invite", created_by_id: admin.id)
      log = AuditLog.find_by!(action: "demo_access#email_approved", company_id: demo.id)
      expect(log).to have_attributes(user_id: admin.id, organization_id: organization.id, event_category: "security")
      expect(log.metadata).to include("email" => "fresh+invite@example.org", "source" => "client_invite", "company_id" => demo.id)

      expect(approve!(demo, "fresh+invite@example.org")).to eq(:listed)
      expect(DemoEmailApproval.where(company_id: demo.id).count).to eq(1)
    end

    it "still approves a staff admin's invite even when the legacy switch is on" do
      described_class.set_only_listed!(company: demo, value: true, actor: admin)

      expect(approve!(demo, "fresh@example.org")).to eq(:approved)
      expect(DemoEmailApproval.where(company_id: demo.id, email: "fresh@example.org")).to exist
      expect(approve!(demo, server_email)).to eq(:listed)
    end

    it "never lets anyone but a staff admin approve" do
      demo_manager = create(:user, organization: organization, company: demo, role: "client", email: server_email)
      [ accountant, demo_manager ].each do |actor|
        expect { approve!(demo, "fresh@example.org", actor: actor) }.to raise_error(DemoAccess::NotApproved)
      end
      expect(DemoEmailApproval.count).to eq(0)
    end

    it "never approves for an admin from another organization" do
      outsider = create(:user, role: "admin")
      expect { approve!(demo, "fresh@example.org", actor: outsider) }.to raise_error(DemoAccess::NotApproved)
    end

    it "leaves live companies alone" do
      expect(approve!(live, "anyone@client.example")).to eq(:not_demo)
      expect(DemoEmailApproval.count).to eq(0)
    end
  end

  describe ".authorize_organization_invite!" do
    let(:demo_org) { create(:organization, demo: true, name: "Practice Demo Firm") }
    let(:super_admin) { create(:user, organization: organization, company: live, role: "super_admin", name: "Super Admin") }
    let(:demo_org_company) { create(:company, organization: demo_org, name: "Practice Demo Primary") }
    let(:demo_org_admin) { create(:user, organization: demo_org, company: demo_org_company, role: "org_admin", name: "Demo Admin") }

    it "approves a staff admin's typed address for a demo organization and audits it" do
      expect(
        described_class.authorize_organization_invite!(
          organization: demo_org,
          email: " <mailto:OrgAdmin+Demo@Example.org> ",
          actor: super_admin,
          source: "org_admin_invite"
        )
      ).to eq(:approved)

      approval = DemoOrganizationEmailApproval.find_by!(organization_id: demo_org.id)
      expect(approval).to have_attributes(email: "orgadmin+demo@example.org", source: "org_admin_invite", created_by_id: super_admin.id)
      expect(DemoOutbound.organization_listed?(demo_org, "ORGADMIN+DEMO@example.org")).to be(true)
      expect(DemoOutbound.organization_permit?(organization: demo_org, email: "orgadmin+demo@example.org", channel: "user_invite_email")).to be(true)
      expect(DemoOutbound.organization_permit?(organization: demo_org, email: "untyped@example.org", channel: "user_invite_email")).to be(false)

      log = AuditLog.find_by!(action: "demo_access#organization_email_approved", organization_id: demo_org.id)
      expect(log).to have_attributes(user_id: super_admin.id, event_category: "security")
      expect(log.metadata).to include("email" => "orgadmin+demo@example.org", "source" => "org_admin_invite")

      expect(
        described_class.authorize_organization_invite!(
          organization: demo_org,
          email: "orgadmin+demo@example.org",
          actor: demo_org_admin,
          source: "staff_invite"
        )
      ).to eq(:listed)
      expect(DemoOrganizationEmailApproval.where(organization_id: demo_org.id).count).to eq(1)
    end

    it "refuses non-admins and admins from other organizations, and leaves live organizations alone" do
      expect {
        described_class.authorize_organization_invite!(organization: demo_org, email: "fresh@example.org", actor: accountant, source: "staff_invite")
      }.to raise_error(DemoAccess::NotApproved)
      expect {
        described_class.authorize_organization_invite!(organization: demo_org, email: "fresh@example.org", actor: admin, source: "staff_invite")
      }.to raise_error(DemoAccess::NotApproved)
      expect(
        described_class.authorize_organization_invite!(organization: organization, email: "anyone@live.example", actor: super_admin, source: "org_admin_invite")
      ).to eq(:not_demo)
      expect(DemoOrganizationEmailApproval.count).to eq(0)
    end
  end

  describe "admin changes" do
    it "adds, removes and switches with an audit row for each" do
      approval = described_class.add!(company: demo, email: "mailto:added@example.org", actor: admin)
      expect(approval).to have_attributes(email: "added@example.org", source: "admin_added")
      platform_admin = create(:user, role: "super_admin")
      expect { described_class.add!(company: demo, email: server_email, actor: platform_admin) }
        .to raise_error(ActiveRecord::RecordInvalid, /already approved on the server/)
      expect { described_class.add!(company: demo, email: "added@example.org", actor: admin) }
        .to raise_error(ActiveRecord::RecordInvalid, /already on this demo's list/)

      described_class.set_only_listed!(company: demo, value: true, actor: admin)
      described_class.set_only_listed!(company: demo, value: true, actor: admin)
      described_class.remove!(company: demo, approval_id: approval.id, actor: admin)

      actions = AuditLog.where(company_id: demo.id).order(:id).pluck(:action)
      expect(actions).to eq(%w[demo_access#email_approved demo_access#only_listed_changed demo_access#email_removed])
      expect(DemoAccessSetting.find_by!(company_id: demo.id)).to have_attributes(only_listed_addresses: true, updated_by_id: admin.id)
    end

    it "never tells an organization admin which addresses are on the server list" do
      approval = described_class.add!(company: demo, email: server_email, actor: admin)
      expect(approval).to have_attributes(email: server_email, source: "admin_added")
      entry = described_class.summary(demo, viewer: admin)[:app_entries].sole
      expect(entry).to include(email: server_email, also_on_server: false)
      expect(described_class.summary(demo, viewer: create(:user, role: "super_admin"))[:app_entries].sole)
        .to include(also_on_server: true)
    end

    it "cleans a pasted address once before approving it" do
      expect(described_class.authorize_invite!(company: demo, email: " <mailto:Fresh%2BOne@Example.org> ", actor: admin, source: "client_invite"))
        .to eq(:approved)
      expect(DemoEmailApproval.find_by!(company_id: demo.id).email).to eq("fresh+one@example.org")
      expect(described_class.authorize_invite!(company: demo, email: "mailto:fresh+one@example.org", actor: accountant, source: "client_invite"))
        .to eq(:listed)
    end

    it "refuses changes from anyone who can't manage users" do
      expect { described_class.add!(company: demo, email: "x@example.org", actor: accountant) }.to raise_error(DemoAccess::Error)
      expect { described_class.set_only_listed!(company: demo, value: true, actor: accountant) }.to raise_error(DemoAccess::Error)
      expect { described_class.add!(company: live, email: "x@example.org", actor: admin) }.to raise_error(DemoAccess::Error)
    end

    it "is off by default, and shows the server list's addresses only to a platform admin" do
      expect(described_class.only_listed?(demo)).to be(false)
      super_admin = create(:user, role: "super_admin")
      expect(described_class.summary(demo, viewer: super_admin))
        .to include(only_listed_addresses: false, server_entry_count: 1, server_entries: [ { email: server_email, has_login: false } ])
      expect(described_class.summary(demo, viewer: admin)).to include(server_entry_count: 1, server_entries: [])
    end

    it "counts a login assigned from another demo as having a login here" do
      other_demo
      described_class.add!(company: demo, email: "tester@example.org", actor: admin)
      approval = described_class.add!(company: other_demo, email: "tester@example.org", actor: admin)
      login = create(:user, company: demo, organization: organization, role: "client", email: "tester@example.org")
      CompanyAssignment.create!(user: login, company: demo)
      CompanyAssignment.create!(user: login, company: other_demo)
      expect(User.find(login.id).accessible_company_ids).to contain_exactly(demo.id, other_demo.id)

      entry = described_class.summary(other_demo, viewer: admin)[:app_entries].sole
      expect(entry).to include(email: "tester@example.org", has_login: true)
      described_class.remove!(company: other_demo, approval_id: approval.id, actor: admin)
      expect(User.find(login.id).accessible_company_ids).to eq([ demo.id ])
    end
  end

  describe "logins" do
    it "lets an approved address hold a demo client login, and closes it when the address is removed" do
      blocked = build(:user, company: demo, organization: organization, role: "client", email: "tester@example.org")
      expect(blocked).not_to be_valid
      expect(blocked.errors.full_messages).to eq([ "Email #{DemoAccess::NOT_APPROVED_MESSAGE}" ])

      approval = described_class.add!(company: demo, email: "tester@example.org", actor: admin)
      login = create(:user, company: demo, organization: organization, role: "client", email: "Tester@Example.org")
      CompanyAssignment.create!(user: login, company: demo)
      CompanyAssignment.create!(user: login, company: other_demo)
      # Only the demo that lists the address opens.
      expect(User.find(login.id).accessible_company_ids).to eq([ demo.id ])
      expect(User.find(login.id).payroll_access_allowed?).to be(true)

      described_class.remove!(company: demo, approval_id: approval.id, actor: admin)
      expect(User.find(login.id).payroll_access_allowed?).to be(false)
      expect(AuditLog.where(action: "demo_access#email_removed").last.metadata).to include("had_login" => true)
    end

    it "closes an employee app link on a demo that no longer lists the login's address" do
      other_demo
      described_class.add!(company: demo, email: "worker@example.org", actor: admin)
      approval = described_class.add!(company: other_demo, email: "worker@example.org", actor: admin)
      login = create(:user, company: demo, organization: organization, role: "portal_employee", email: "worker@example.org")
      link = instance_double(EmployeeAccountLink, activation_locked?: false, portal_enabled?: true, company: other_demo, company_id: other_demo.id)
      allow(EmployeeLinks).to receive_messages(origin_allows_company?: true, demo_boundary_allows?: true,
        demo_request_allowed?: true, demo_origin_allowed?: true)

      expect(EmployeeLinks.openable?(login, link, azp: "https://example.test")).to be(true)
      described_class.remove!(company: other_demo, approval_id: approval.id, actor: admin)
      expect(User.find(login.id).payroll_access_allowed?).to be(true)
      expect(EmployeeLinks.openable?(login, link, azp: "https://example.test")).to be(false)
      # Firm staff with an employee link are not held to the demo list.
      expect(EmployeeLinks.openable?(admin, link, azp: "https://example.test")).to be(true)
    end

    it "counts an employee app login whose former link still has access as having a login" do
      described_class.add!(company: demo, email: "worker@example.org", actor: admin)
      login = create(:user, company: live, organization: organization, role: "portal_employee", email: "worker@example.org")
      employee = create(:employee, company: demo, department: create(:department, company: demo))
      link = EmployeeAccountLink.create!(company: demo, employee: employee, user: login, status: "active")
      link.update_columns(status: "former", former_access_until: 1.day.from_now)
      expect(described_class.login_emails(demo)).to include("worker@example.org")

      link.update_columns(former_access_until: 1.minute.ago)
      expect(described_class.login_emails(demo)).not_to include("worker@example.org")
    end

    it "answers a failed approval check as false without aborting the caller's transaction" do
      allow(DemoEmailApproval.connection).to receive(:select_value).and_wrap_original do |original, sql, *rest|
        original.call(sql.include?("payroll_demo_email_approved") ? "SELECT 1 / 0" : sql, *rest)
      end
      ApplicationRecord.transaction do
        expect(DemoEmailApproval.approved?(company_id: demo.id, email: "tester@example.org")).to be(false)
        expect(User.where(id: admin.id).exists?).to be(true)
      end
    end

    it "says only that an address is invalid, once" do
      login = build(:user, company: demo, organization: organization, role: "client", email: "not-an-email")
      expect(login).not_to be_valid
      expect(login.errors.full_messages).to eq([ "Email is invalid" ])
    end

    it "stores a pasted mailto link as the address alone" do
      login = create(:user, company: live, organization: organization, role: "accountant", email: "MAILTO:Pasted+One@Example.org?subject=hi")
      expect(login.email).to eq("Pasted+One@Example.org")
    end
  end

  describe "outbound guardrail" do
    let(:real_looking) { "maria.cruz@gmail.com" }
    let(:employee) { create(:employee, company: demo, department: create(:department, company: demo), email: real_looking) }

    before { allow_any_instance_of(CompanyFeatures).to receive(:employee_portal_enabled?).and_return(true) }

    it "sends nothing to an address that only appears on a demo employee record" do
      expect(employee.email).to eq(real_looking)
      DemoEmailApproval.create!(company: demo, email: "tester@example.org", source: "admin_added", created_by: admin)

      DemoOutbound::EMPLOYEE_CHANNELS.each do |channel|
        expect(DemoOutbound.permit?(company: demo, email: employee.email, channel: channel)).to be(false)
      end
      expect(DemoOutbound.permit?(company: demo, email: employee.email, channel: "portal_notification")).to be(false)
      expect(DemoOutbound.filter(company: demo, emails: [ employee.email, "tester@example.org" ], channel: "payroll_reminder"))
        .to eq([ "tester@example.org" ])
      expect(DemoOutbound.contact_email_allowed?(demo, "someone.else@gmail.com")).to be(false)

      payload = DemoOutbound.scoped(demo) do
        DemoOutbound.filter_payload(to: [ employee.email ], cc: [ "tester@example.org" ], reply_to: employee.email, subject: "Pay stub")
      end
      expect(payload).to be_nil

      log = AuditLog.where(action: "outbound#recipient_refused", company_id: demo.id).last
      expect(log.metadata.to_json).not_to include("maria.cruz")
    end

    it "sends to an approved demo address only from the demo that approved it" do
      approve!(demo, real_looking)
      expect(DemoOutbound.permit?(company: demo, email: real_looking, channel: "employee_link_invite")).to be(true)
      expect(DemoOutbound.permit?(company: other_demo, email: real_looking, channel: "employee_link_invite")).to be(false)
      payload = DemoOutbound.scoped(demo) { DemoOutbound.filter_payload(to: [ real_looking ], subject: "Hello") }
      expect(payload).to include(to: [ real_looking ], subject: "[Demo] Hello")
    end

    it "still refuses reserved non-delivering domains it can't deliver to" do
      expect(DemoOutbound.permit?(company: demo, email: "someone@elsewhere.example", channel: "test")).to be(false)
      expect(DemoOutbound.contact_email_allowed?(demo, "someone@elsewhere.example")).to be(true)
    end

    it "never touches live company mail" do
      expect(DemoOutbound.permit?(company: live, email: real_looking, channel: "portal_notification")).to be(true)
    end
  end

  describe "company transfer" do
    # Harbor Finch moves to its own demo organization through
    # OrganizationCompanyTransfer (p2.03b). The list and switch are keyed by
    # company alone, so they move with it; only who added them is cleared.
    it "keeps the list and switch with the company and clears people left behind" do
      expect(DemoEmailApproval.column_names).not_to include("organization_id")
      expect(DemoAccessSetting.column_names).not_to include("organization_id")
      approval = described_class.add!(company: demo, email: "tester@example.org", actor: admin)
      described_class.set_only_listed!(company: demo, value: true, actor: admin)
      destination = create(:organization)

      TenantScope.as_system(reason: "Spec: company transfer cleanup") do
        OrganizationCompanyTransfer.new(company: demo).send(:clear_demo_access_users!, User.where(organization_id: destination.id).select(:id))
      end

      expect(approval.reload).to have_attributes(company_id: demo.id, created_by_id: nil)
      expect(DemoAccessSetting.find_by!(company_id: demo.id)).to have_attributes(only_listed_addresses: true, updated_by_id: nil)
      expect(DemoOutbound.listed?(demo, "tester@example.org")).to be(true)
    end
  end
end
