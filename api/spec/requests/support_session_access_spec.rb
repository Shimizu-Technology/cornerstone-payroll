# frozen_string_literal: true

require "rails_helper"

# A support session only looks. Under Clerk's "Sign in as" (an `act` claim)
# the server sees the other person's login, so no invite, new login, or
# change to someone's sign-in or access goes out as them: each is refused
# with 403 and code "impersonated", and nothing is written or sent. The same
# person in their own session still can. View As is refused as read only
# before any of this (ViewAsEnforcement). Fictional people only; no real
# email goes out (Clerk is a double).
RSpec.describe "Invites and login changes during Sign in as", type: :request do
  include EmployeeLinkHelpers
  include DemoCompanyHelpers
  include W9SpecHelpers

  let(:organization) { create(:organization, name: "Example Bookkeeping") }
  let!(:company) { create(:company, organization: organization, name: "Example Noodle Bar") }
  let!(:other_client) { create(:company, organization: organization, name: "Example Bakery") }
  let!(:admin) do
    create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_ssa_admin", name: "Avery Admin")
  end
  let!(:accountant) do
    create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_ssa_accountant",
      name: "Robin Ledger", email: "robin.ledger@example.test")
  end
  let!(:pending_person) do
    create(:user, role: :accountant, organization: organization, company: company, clerk_id: nil,
      invitation_status: "pending", invited_at: 2.days.ago, name: "Sam Pending", email: "sam.pending@example.test")
  end
  let!(:turned_off) do
    create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_ssa_off",
      active: false, name: "Kai Off", email: "kai.off@example.test")
  end
  let(:act) { { "sub" => "user_ssa_support" } }

  def headers(sign_in_as:, as: admin, target: company)
    claims = sign_in_as ? { act: act } : {}
    bearer(as.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, **claims)
      .merge("X-Company-Id" => target.id.to_s, "X-Organization-Id" => organization.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def expect_refused(message = SupportSessionRefusal::ACCESS_MESSAGE)
    expect(response).to have_http_status(:forbidden), response.body
    expect(response.parsed_body).to eq("error" => message, "code" => "impersonated")
  end

  def logins
    User.order(:id).pluck(:id, :name, :role, :active, :invitation_status, :invited_at, :clerk_id)
  end

  def user_requests(sign_in_as:)
    h = headers(sign_in_as: sign_in_as)
    {
      create: -> { post "/api/v1/admin/users", headers: h, params: { user: { email: "new.person@example.test", name: "New Person", role: "accountant", company_ids: [ company.id ] } }.to_json },
      create_client_invite: -> { post "/api/v1/admin/client_invites", headers: h, params: { company_id: company.id, invite: { name: "Mina Example", email: "mina@example.test", access: "manager" } }.to_json },
      update: -> { patch "/api/v1/admin/users/#{accountant.id}", headers: h, params: { user: { name: "Robin Renamed" } }.to_json },
      deactivate: -> { post "/api/v1/admin/users/#{accountant.id}/deactivate", headers: h },
      activate: -> { post "/api/v1/admin/users/#{turned_off.id}/activate", headers: h },
      resend_invitation: -> { post "/api/v1/admin/users/#{pending_person.id}/resend_invitation", headers: h },
      destroy: -> { delete "/api/v1/admin/users/#{pending_person.id}", headers: h }
    }
  end

  describe "Users & access and Invite someone" do
    it "refuses each invite and login change under Sign in as, and writes or sends nothing" do
      before_logins = logins
      before_assignments = CompanyAssignment.order(:id).pluck(:id, :user_id, :company_id)
      before_audits = AuditLog.count

      user_requests(sign_in_as: true).each do |action, request|
        request.call
        expect_refused
      rescue RSpec::Expectations::ExpectationNotMetError => e
        raise e.exception("#{action}: #{e.message}")
      end
      # Login recovery and moving a practice login change who signs in, too.
      post "/api/v1/admin/users/#{pending_person.id}/lookup_clerk_id", headers: headers(sign_in_as: true), params: { clerk_id: "user_ssa_other" }.to_json
      expect_refused
      post "/api/v1/admin/users/#{pending_person.id}/bind_clerk_id", headers: headers(sign_in_as: true),
        params: { clerk_id: "user_ssa_other", confirm_email: pending_person.email }.to_json
      expect_refused
      post "/api/v1/admin/users/#{pending_person.id}/move_practice_copy", headers: headers(sign_in_as: true), params: { company_id: other_client.id }.to_json
      expect_refused

      expect(logins).to eq(before_logins)
      expect(CompanyAssignment.order(:id).pluck(:id, :user_id, :company_id)).to eq(before_assignments)
      # Only the sign-in itself is recorded; no change is.
      expect(AuditLog.order(:id).offset(before_audits).pluck(:action).uniq).to eq([ "authentication#signed_in" ])
      expect(clerk_invitations).to be_empty
    end

    it "still lists everyone under Sign in as, with no recovery or two-step reset offered" do
      get "/api/v1/admin/users", headers: headers(sign_in_as: true)

      expect(response).to have_http_status(:ok), response.body
      rows = response.parsed_body.fetch("data")
      expect(rows.map { |row| row.fetch("name") }).to include("Robin Ledger", "Sam Pending", "Kai Off")
      expect(rows.map { |row| row.values_at("can_recover_clerk_invitation", "can_reset_two_step") }.flatten.uniq).to eq([ false ])

      get "/api/v1/admin/users", headers: headers(sign_in_as: false)
      expect(response.parsed_body.fetch("data").find { |row| row["id"] == pending_person.id }["can_recover_clerk_invitation"]).to be(true)
    end

    it "lets the same admin in their own session do each of them" do
      requests = user_requests(sign_in_as: false)

      requests.fetch(:create).call
      expect(response).to have_http_status(:created), response.body
      expect(User.find_by(email: "new.person@example.test")).to have_attributes(role: "accountant", invited_by_id: admin.id)

      requests.fetch(:create_client_invite).call
      expect(response).to have_http_status(:created), response.body
      expect(User.find_by(email: "mina@example.test")).to have_attributes(role: "client", client_access_level: "manager")

      requests.fetch(:update).call
      expect(response).to have_http_status(:ok), response.body
      expect(accountant.reload.name).to eq("Robin Renamed")

      requests.fetch(:deactivate).call
      expect(response).to have_http_status(:ok), response.body
      expect(accountant.reload.active).to be(false)

      requests.fetch(:activate).call
      expect(response).to have_http_status(:ok), response.body
      expect(turned_off.reload.active).to be(true)

      requests.fetch(:resend_invitation).call
      expect(response).to have_http_status(:ok), response.body
      expect(clerk_invitations.map { |options| options[:email_address] || options[:email] }.compact).to include("sam.pending@example.test")

      requests.fetch(:destroy).call
      expect(response).to have_http_status(:no_content), response.body
      expect(User.exists?(pending_person.id)).to be(false)
    end
  end

  describe "client access (company assignments)" do
    it "refuses adding, changing, removing or replacing someone's clients under Sign in as" do
      assignment = CompanyAssignment.create!(user: accountant, company: other_client)
      before_assignments = CompanyAssignment.order(:id).pluck(:id, :user_id, :company_id, :client_management)
      h = headers(sign_in_as: true)

      post "/api/v1/admin/company_assignments", headers: h, params: { company_assignment: { user_id: accountant.id, company_id: company.id } }.to_json
      expect_refused
      patch "/api/v1/admin/company_assignments/#{assignment.id}", headers: h, params: { company_assignment: { client_management: true } }.to_json
      expect_refused
      delete "/api/v1/admin/company_assignments/#{assignment.id}", headers: h
      expect_refused
      put "/api/v1/admin/company_assignments/bulk_update", headers: h, params: { user_id: accountant.id, company_ids: [ company.id ] }.to_json
      expect_refused

      expect(CompanyAssignment.order(:id).pluck(:id, :user_id, :company_id, :client_management)).to eq(before_assignments)

      # Looking still works, and the admin's own session still changes it.
      get "/api/v1/admin/company_assignments", headers: h, params: { user_id: accountant.id }
      expect(response).to have_http_status(:ok), response.body
      put "/api/v1/admin/company_assignments/bulk_update", headers: headers(sign_in_as: false),
        params: { user_id: accountant.id, company_ids: [ company.id ] }.to_json
      expect(response).to have_http_status(:ok), response.body
      expect(accountant.company_assignments.reload.map(&:company_id)).to eq([ company.id ])
    end
  end

  describe "Demo access" do
    let!(:demo) { create_demo_company(organization: organization) }

    it "refuses approving, switching or removing demo addresses under Sign in as" do
      post "/api/v1/admin/demo_access/#{demo.id}/emails", headers: headers(sign_in_as: false), params: { email: "tester@example.test" }.to_json
      expect(response).to have_http_status(:created), response.body
      entry = response.parsed_body.dig("data", "app_entries").sole
      before = DemoAccess.summary(demo, viewer: admin)
      h = headers(sign_in_as: true)

      post "/api/v1/admin/demo_access/#{demo.id}/emails", headers: h, params: { email: "other@example.test" }.to_json
      expect_refused
      patch "/api/v1/admin/demo_access/#{demo.id}", headers: h, params: { only_listed_addresses: true }.to_json
      expect_refused
      delete "/api/v1/admin/demo_access/#{demo.id}/emails/#{entry['id']}", headers: h
      expect_refused

      expect(DemoAccess.summary(demo, viewer: admin)).to eq(before)
      get "/api/v1/admin/demo_access/#{demo.id}", headers: h
      expect(response).to have_http_status(:ok), response.body
    end
  end

  describe "a contractor's W-9, from staff" do
    let(:contractor) do
      create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
        first_name: "Casey", last_name: "Example", email: "casey@example.test",
        ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
    end
    let(:base) { "/api/v1/admin/employees/#{contractor.id}/w9" }

    before do
      stub_w9_fingerprint_key!
      create_approved_w9_ceremony!
      TenantScope.with_company(company.id) do
        enable_w9_digital!(company, admin)
        enable_signed_form_uploads!(company, admin)
      end
      allow(W9Notifications::InviteEmail).to receive(:deliver_invite).and_return(:captured)
    end

    def w9_rows
      TenantScope.with_company(company.id) do
        [ EmployeeW9Invite.count, EmployeeSignedFormUpload.count, EmployeeW9Submission.count, EmployeeW9ReviewRequest.count ]
      end
    end

    def invite!(sign_in_as:)
      post "#{base}/invites", headers: headers(sign_in_as: sign_in_as),
        params: { recipient_email: contractor.email, email_binding_confirmed: true }.to_json
    end

    def paper_upload!(sign_in_as:)
      post "#{base}/paper_upload", params: { file: synthetic_pdf_upload, received_on: Date.current.iso8601, legibility_confirmed: true },
        headers: headers(sign_in_as: sign_in_as).except("CONTENT_TYPE")
    end

    it "shows the page read only with the reason, and refuses the invite and the paper upload" do
      get base, headers: headers(sign_in_as: true)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("data")).to include("can_invite" => false, "can_upload_paper" => false,
        "read_only_reason" => OnboardingForms::Guard::IMPERSONATION_MESSAGE)

      invite!(sign_in_as: true)
      expect_refused(OnboardingForms::Guard::IMPERSONATION_MESSAGE)
      paper_upload!(sign_in_as: true)
      expect_refused(OnboardingForms::Guard::IMPERSONATION_MESSAGE)

      expect(w9_rows).to eq([ 0, 0, 0, 0 ])
      expect(W9Notifications::InviteEmail).not_to have_received(:deliver_invite)
    end

    it "lets staff in their own session send the request and upload the paper copy" do
      get base, headers: headers(sign_in_as: false)
      expect(response.parsed_body.fetch("data")).to include("can_invite" => true, "can_upload_paper" => true, "read_only_reason" => nil)

      invite!(sign_in_as: false)
      expect(response).to have_http_status(:created), response.body
      expect(W9Notifications::InviteEmail).to have_received(:deliver_invite).once

      paper_upload!(sign_in_as: false)
      expect(response).to have_http_status(:created), response.body
      expect(w9_rows.first(2)).to eq([ 1, 1 ])
    end
  end
end
