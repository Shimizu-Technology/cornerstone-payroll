# frozen_string_literal: true

require "rails_helper"

# A support session only looks. Clerk's "Sign in as" (an `act` claim) can't
# invite, resend, unlock, turn off, reset or print an employee app sign-up,
# one person or a group, for staff or a client manager. View As is refused
# as read only before it gets here. Nothing here sends a real email.
# Fictional people only.
RSpec.describe "Employee app changes during Sign in as", type: :request do
  include EmployeeLinkHelpers

  let(:organization) { create(:organization, name: "Example Bookkeeping") }
  let(:company) { create(:company, organization: organization, name: "Example Noodle Bar") }
  let(:other_company) { create(:company, name: "Other Example Diner") }
  let(:staff) { create(:user, company: company, organization: organization, role: :admin, clerk_id: "user_sia_staff") }
  let(:manager) { client_user("user_sia_manager") }
  let(:viewer) { client_user("user_sia_viewer", client_access_level: "viewer") }
  let(:employee) do
    create(:employee, company: company, first_name: "Sample", last_name: "Worker",
      email: "sample.worker@example.test", phone: "671-555-0101", date_of_birth: Date.new(1991, 1, 2))
  end
  let(:act) { { "sub" => "user_sia_support" } }

  def client_user(clerk_id, **attributes)
    create(:user, company: company, organization: organization, role: :client, clerk_id: clerk_id, **attributes).tap do |user|
      CompanyAssignment.create!(user: user, company: company)
    end
  end

  def base(actor)
    "/api/v1/#{actor.client? ? 'client' : 'admin'}"
  end

  def headers(actor, target: company, sign_in_as: false)
    claims = sign_in_as ? { act: act } : {}
    bearer(actor.clerk_id, **claims).merge("X-Company-Id" => target.id.to_s)
  end

  def change(actor, operation, sign_in_as: true, **payload)
    post "#{base(actor)}/employees/#{employee.id}/employee_app/#{operation}",
      headers: headers(actor, sign_in_as: sign_in_as), params: payload, as: :json
  end

  def group(actor, path, sign_in_as: true, target: company, **payload)
    post "#{base(actor)}/employee_app_rollout/#{target.id}/#{path}", headers: headers(actor, target: target, sign_in_as: sign_in_as),
      params: { employee_ids: [ employee.id ], request_key: SecureRandom.uuid }.merge(payload), as: :json
  end

  def expect_sign_in_as_refused
    expect(response).to have_http_status(:forbidden), response.body
    expect(response.parsed_body).to include("error" => OnboardingForms::Guard::IMPERSONATION_MESSAGE, "code" => "impersonated")
  end

  def link_state(link)
    link.reload.attributes.slice("status", "invite_code_digest", "invite_sent_at", "activation_locked_at", "revoked_at",
      "failed_activation_attempts", "invite_expires_at")
  end

  before do
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
    enable_employee_app!(company)
  end

  it "refuses a first invite from one person's record, by email or printed code, for staff and a client manager" do
    change(staff, "invite", delivery: "code")
    expect_sign_in_as_refused
    change(staff, "invite", delivery: "email")
    expect_sign_in_as_refused
    change(manager, "invite", delivery: "email")
    expect_sign_in_as_refused

    expect(EmployeeAccountLink.where(employee: employee)).to be_empty
    expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
  end

  it "refuses resend, unlock, turn off, reset sign-up and replace phone login, and changes nothing" do
    link = invite!(employee, actor: staff, delivery: "email").link
    link.update!(failed_activation_attempts: 5, activation_locked_at: Time.current, activation_locked_until: 24.hours.from_now)
    before_state = link_state(link)

    [ staff, manager ].each do |actor|
      change(actor, "resend", access_id: link.id, delivery: "email")
      expect_sign_in_as_refused
      change(actor, "unlock", access_id: link.id)
      expect_sign_in_as_refused
      change(actor, "revoke", access_id: link.id, reason: "Left the restaurant")
      expect_sign_in_as_refused
    end
    change(staff, "reset_sign_up", access_id: link.id, reason: "Wrong email", delivery: "code")
    expect_sign_in_as_refused
    change(staff, "replace_phone_login", access_id: link.id, reason: "Lost phone", identity_check_method: "in_person")
    expect_sign_in_as_refused

    expect(link_state(link)).to eq(before_state)
    expect(EmployeeAccountLink.where(employee: employee).count).to eq(1)
    # Only the setup invite, sent under staff's own sign-in.
    expect(EmployeeLinks::InviteEmail).to have_received(:deliver).once
  end

  it "refuses group invites and group resends, by email or printed code, and starts no group" do
    group(staff, "invite", delivery: "email")
    expect_sign_in_as_refused
    group(staff, "invite", delivery: "code")
    expect_sign_in_as_refused
    group(manager, "invite", delivery: "email")
    expect_sign_in_as_refused
    group(staff, "resend", delivery: "email")
    expect_sign_in_as_refused
    group(manager, "resend")
    expect_sign_in_as_refused

    perform_enqueued_jobs
    expect(EmployeeAppInviteBatch.latest(company)).to be_nil
    expect(EmployeeAccountLink.where(employee: employee)).to be_empty
    expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
  end

  it "shows no Unlock or Turn off during Sign in as, and keeps them for the person's own sign-in" do
    link = invite!(employee, actor: staff, delivery: "email").link
    link.update!(failed_activation_attempts: 5, activation_locked_at: Time.current, activation_locked_until: 24.hours.from_now)

    [ staff, manager ].each do |actor|
      get "#{base(actor)}/employees/#{employee.id}/employee_app", headers: headers(actor, sign_in_as: true)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["data"]).to include("can_manage_invites" => false, "can_unlock" => false, "can_revoke" => false)

      get "#{base(actor)}/employees/#{employee.id}/employee_app", headers: headers(actor)
      expect(response.parsed_body["data"]).to include("can_manage_invites" => true, "can_unlock" => true, "can_revoke" => true)
    end
  end

  it "offers no printed codes or phone login replacement during Sign in as, and keeps them for staff's own sign-in" do
    invite!(employee, actor: staff, delivery: "email")
    owner = create(:user, company: company, organization: organization, role: :org_admin, clerk_id: "user_sia_owner")
    paths = [ "/api/v1/admin/employee_app_rollout/#{company.id}", "/api/v1/admin/employees/#{employee.id}/employee_app" ]
    { true => false, false => true }.each do |sign_in_as, offered|
      page, person = paths.map do |path|
        get path, headers: headers(owner, sign_in_as: sign_in_as)
        expect(response).to have_http_status(:ok), response.body
        response.parsed_body.fetch("data")
      end
      expect(page).to include("can_print_codes" => offered, "can_manage_invites" => offered)
      expect(person).to include("can_print_codes" => offered, "can_replace_phone_login" => offered, "staff_actions" => true)
    end
  end

  it "still lets staff and a client manager send invites under their own sign-in" do
    change(staff, "invite", sign_in_as: false, delivery: "email")
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("email_status" => "sent")

    second = create(:employee, company: company, first_name: "Second", last_name: "Worker",
      email: "second.worker@example.test", phone: "671-555-0102")
    post "#{base(manager)}/employee_app_rollout/#{company.id}/invite", headers: headers(manager), as: :json,
      params: { employee_ids: [ second.id ], delivery: "email", request_key: SecureRandom.uuid }
    expect(response).to have_http_status(:accepted), response.body
  end

  it "refuses a viewer and another company before anything else, and View As as read only" do
    change(viewer, "invite", sign_in_as: false, delivery: "email")
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).not_to eq("impersonated")

    outsider = create(:user, company: other_company, role: :client, clerk_id: "user_sia_outsider").tap do |user|
      CompanyAssignment.create!(user: user, company: other_company)
    end
    group(outsider, "invite", target: company, delivery: "email")
    expect(response.status).to be_in([ 403, 404 ])
    expect(response.parsed_body["code"]).not_to eq("impersonated")

    worker_login = create(:user, company: company, role: :portal_employee, clerk_id: "user_sia_worker", email: employee.email)
    post "/api/v1/admin/employees/#{employee.id}/employee_app/invite", headers: headers(worker_login, sign_in_as: true),
      params: { delivery: "email" }, as: :json
    expect(response.status).to be_in([ 401, 403, 404 ])

    support = create(:user, company: company, organization: organization, role: :super_admin, view_as_allowed: true,
      clerk_id: "user_sia_view_as", name: "Support Example")
    saved = ENV["REQUIRE_MFA"]
    ENV["REQUIRE_MFA"] = "true"
    begin
      auth = bearer(support.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true)
      post "/api/v1/auth/view_as", params: { target_type: "client", target_id: manager.id, reason: "Check an invite question" },
        headers: auth.merge("X-Company-Id" => company.id.to_s), as: :json
      expect(response).to have_http_status(:created), response.body
      post "/api/v1/client/employees/#{employee.id}/employee_app/invite", as: :json,
        headers: auth.merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"), "X-Company-Id" => company.id.to_s),
        params: { delivery: "email" }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "view_as_read_only")
    ensure
      ENV["REQUIRE_MFA"] = saved
    end

    expect(EmployeeAccountLink.where(employee: employee)).to be_empty
    expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
  end
end
