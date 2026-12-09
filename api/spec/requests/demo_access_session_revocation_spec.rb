# frozen_string_literal: true

require "rails_helper"

# Settings → Demo access: removing an address from a demo ends the access of
# a demo login left with none, the way a deactivation does. Its sessions from
# before the removal stay refused even if the address is listed again, its
# Clerk sessions and any open invitation are ended after commit, and a login
# that keeps another listed demo (or the server list) is left alone.
RSpec.describe "Demo access removal ends sessions", type: :request do
  include EmployeeLinkHelpers
  include ActiveJob::TestHelper

  let(:organization) { create(:organization) }
  let!(:live) { create(:company, organization: organization, name: "Live Client") }
  let!(:demo) { create_demo_company(organization: organization) }
  let!(:catering) { create_demo_company(organization: organization, name: "Harbor Finch Catering", fixture_key: "harbor-finch-catering") }
  let!(:admin) { create(:user, company: live, organization: organization, role: "admin") }
  let(:server_email) { "reviewer+manager@demo-mail.example" }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = server_email
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  def demo_client(email, companies: [ demo ], clerk_id: "user_#{SecureRandom.hex(6)}")
    companies.each { |company| DemoAccess.add!(company: company, email: email, actor: admin) unless DemoOutbound.allowed?(email) }
    create(:user, company: companies.first, organization: organization, role: "client", email: email, clerk_id: clerk_id).tap do |login|
      companies.each { |company| CompanyAssignment.create!(user: login, company: company) }
    end
  end

  def remove!(company, email)
    approval = DemoEmailApproval.find_by!(company_id: company.id, email: email)
    DemoAccess.remove!(company: company, approval_id: approval.id, actor: admin)
  end

  it "fences, and ends the Clerk sessions of, a login left with no access" do
    login = demo_client("tester@example.org")

    expect { remove!(demo, "tester@example.org") }
      .to have_enqueued_job(RevokeEmployeeSessionsJob).with(login.id, kind_of(String))
      .and have_enqueued_job(CloseDemoInvitationJob).with(login.id)
    closed_at = login.reload.deactivated_at
    expect(closed_at).to be_present
    expect(login.active).to be(true)

    # Listed again later: a session from before the removal stays refused and
    # a new sign-in works.
    DemoAccess.add!(company: demo, email: "tester@example.org", actor: admin)
    clerk_session!("sess_before_removal", user_id: login.clerk_id, created_at: closed_at - 1.hour)
    clerk_session!("sess_after_relisting", user_id: login.clerk_id, created_at: closed_at + 10.minutes)

    get "/api/v1/auth/me", headers: bearer(login.clerk_id, sid: "sess_before_removal")
    expect(response).to have_http_status(:unauthorized), response.body
    expect(response.parsed_body["code"]).to eq("session_predates_reactivation")

    get "/api/v1/auth/me", headers: bearer(login.clerk_id, sid: "sess_after_relisting")
    expect(response).to have_http_status(:ok), response.body
  end

  it "ends Clerk sessions until Clerk confirms, without undoing the removal" do
    login = demo_client("tester@example.org")
    remove!(demo, "tester@example.org")
    expect(DemoEmailApproval.where(company_id: demo.id)).to be_empty

    allow(clerk).to receive(:revoke_user_sessions).and_return({ success: false, error: "Clerk unavailable" })
    expect { perform_enqueued_jobs(only: RevokeEmployeeSessionsJob) }.not_to raise_error
    expect(clerk).to have_received(:revoke_user_sessions)
      .with(login.clerk_id, created_before: SharedIdentity::SessionFence.cutoff(login.reload.deactivated_at))
    expect(RevokeEmployeeSessionsJob).to have_been_enqueued.with(login.id, kind_of(String))
    expect(DemoEmailApproval.where(company_id: demo.id)).to be_empty
  end

  it "leaves a login alone that keeps another listed demo or is on the server list" do
    multi = demo_client("multi@example.org", companies: [ demo, catering ])
    server = demo_client(server_email)

    expect { remove!(catering, "multi@example.org") }
      .not_to have_enqueued_job(RevokeEmployeeSessionsJob)
    expect(multi.reload.deactivated_at).to be_nil
    expect(User.find(multi.id).accessible_company_ids).to eq([ demo.id ])

    DemoEmailApproval.create!(company: demo, email: server_email, source: "admin_added", created_by: admin)
    expect { remove!(demo, server_email) }
      .not_to have_enqueued_job(CloseDemoInvitationJob)
    expect(server.reload.deactivated_at).to be_nil
  end

  describe CloseDemoInvitationJob do
    let(:pending) do
      DemoAccess.add!(company: demo, email: "pending@example.org", actor: admin)
      create(:user, company: demo, organization: organization, role: "client", email: "pending@example.org",
        clerk_id: "pending_#{SecureRandom.uuid}", invitation_status: "pending", clerk_invitation_id: "inv_demo_pending",
        invite_nonce_digest: "digest", invite_nonce_expires_at: 1.day.from_now).tap do |login|
        CompanyAssignment.create!(user: login, company: demo)
      end
    end

    it "closes a pending login's open invitation once Clerk confirms, and retries until it does" do
      expect { remove!(demo, pending.email) }.to have_enqueued_job(described_class).with(pending.id)
      invitation = instance_double(PayrollInvitation)
      allow(PayrollInvitation).to receive(:new).and_return(invitation)

      allow(invitation).to receive(:close_invitation).with("inv_demo_pending").and_return(:unconfirmed)
      described_class.perform_now(pending.id)
      expect(pending.reload).to have_attributes(clerk_invitation_id: "inv_demo_pending", invite_nonce_digest: "digest")
      expect(described_class).to have_been_enqueued.with(pending.id).at_least(:twice)

      allow(invitation).to receive(:close_invitation).with("inv_demo_pending").and_return(:closed)
      described_class.perform_now(pending.id)
      expect(pending.reload).to have_attributes(clerk_invitation_id: nil, invite_nonce_digest: nil, invite_nonce_expires_at: nil)
    end
  end

  describe "the employee view list" do
    it "drops a demo that no longer lists the login's address" do
      [ demo, catering ].each { |company| DemoAccess.add!(company: company, email: "worker@example.org", actor: admin) }
      worker = create(:user, company: demo, organization: organization, role: "portal_employee", email: "worker@example.org")
      links = [ demo, catering ].map do |company|
        employee = create(:employee, company: company, department: create(:department, company: company))
        EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active")
      end
      allow_any_instance_of(EmployeeAccountLink).to receive(:portal_enabled?).and_return(true)
      expect(EmployeeLinks::AppUrl.employee_companies_for_login(User.find(worker.id))).to contain_exactly(demo, catering)

      remove!(catering, "worker@example.org")
      expect(EmployeeLinks::AppUrl.employee_companies_for_login(User.find(worker.id))).to eq([ demo ])
      expect(links.map(&:reload).map(&:status)).to eq(%w[active active])
    end
  end
end
