# frozen_string_literal: true

require "rails_helper"

# After Cornerstone replaces a worker's phone login (ReplacePhoneLogin), the
# worker's open invite is a fresh printed code. A client manager who then
# changes the email on file and resends by email can't route that invite to
# their own login or start a new sign-up at an address they chose: only
# Cornerstone staff start one. Real token verification and the RLS guard,
# with Clerk's Backend API as a double (as in the phone sign-in spec).
RSpec.describe "Employee app re-invite after a phone login was replaced", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company, name: "Example Diner") }
  let(:staff) { create(:user, role: :admin, company: company, clerk_id: "user_phone_staff") }
  let(:org_admin) { create(:user, role: :org_admin, company: company, clerk_id: "user_phone_org_admin") }
  let(:manager) do
    create(:user, role: :client, company: company, name: "Casey Manager", email: "casey.manager@example.net",
      clerk_id: "user_phone_manager").tap { |user| CompanyAssignment.create!(user: user, company: company) }
  end
  let(:employee) do
    create(:employee, company: company, first_name: "Riley", last_name: "Santos", email: nil,
      date_of_birth: Date.new(1990, 4, 12))
  end
  let(:clerk_phone_users) { [] }

  before do
    enable_employee_app!(company)
    profile = company.client_operating_profiles.order(:effective_on).last
    profile.update_columns(options: profile.options.deep_merge("employee_portal" => { "phone_sign_in" => true }))
    allow(MfaPolicy).to receive(:enabled?).and_return(true)
    allow(ClerkPhoneSignInGuard).to receive(:safe?).and_return(true)
    allow(clerk).to receive(:create_phone_user) do |phone_number:, password:, public_metadata:|
      clerk_phone_users << { phone_number: phone_number, password: password, public_metadata: public_metadata }
      { success: true, user_id: "user_phone_#{clerk_phone_users.length}", phone_number_id: "idn_#{clerk_phone_users.length}" }
    end
    allow(clerk).to receive(:reserve_phone_for_second_factor).and_return(success: true)
    allow(clerk).to receive(:update_user_password).and_return(success: true)
    allow(clerk).to receive(:users_with_phone_number).and_return([])
    allow(clerk).to receive(:lookup_user).and_return(missing: true)
    allow(clerk).to receive(:update_public_metadata).and_return(success: true)
    allow(clerk).to receive(:revoke_user_sessions).and_return(success: true, revoked: 1)
  end

  def replace!(link)
    as_staff_in(company) do
      EmployeeLinks::ReplacePhoneLogin.call(link: link.reload, actor: org_admin, reason: "New number",
        identity_check_method: "in_person")
    end
  end

  # A worker signed up with a printed code and a phone; returns the active link.
  def phone_worker!
    invite = invite!(employee, actor: staff, delivery: "code")
    post_activation(activation_params(employee, code: invite.code, phone: "671-555-0123", password: "Fictional-Pass-2026",
      email: nil).compact)
    created = clerk_phone_users.sole
    allow(clerk).to receive(:fetch_user).with("user_phone_1").and_return(
      "id" => "user_phone_1", "public_metadata" => created.fetch(:public_metadata).deep_stringify_keys,
      "email_addresses" => [], "external_accounts" => [], "web3_wallets" => [], "password_enabled" => true,
      "totp_enabled" => false, "created_at" => 1.minute.ago.to_i * 1000,
      "phone_numbers" => [ { "phone_number" => "+16715550123", "reserved_for_second_factor" => true,
                             "verification" => { "status" => "verified", "strategy" => "admin" } } ]
    )
    get "/api/v1/auth/me", headers: bearer("user_phone_1", fva: [ 0, 0 ], two_factor_enabled: true)
    expect(invite.link.reload).to be_active
    invite.link
  end

  # The same worker after Cornerstone replaced that phone login; returns the
  # fresh printed-code link.
  def replaced_phone_login!
    link = phone_worker!
    replaced = link.user
    result = replace!(link)
    expect(result).to have_attributes(path: "sign_up")
    expect(replaced.reload).to have_attributes(clerk_id: nil, deactivation_reason: "phone_login_replaced")
    [ result.link.reload, replaced ]
  end

  def headers(actor)
    # Two-step sign-in is on here (phone sign-in needs it).
    bearer(actor.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => company.id.to_s)
  end

  def edit_employee(**fields)
    patch "/api/v1/client/employees/#{employee.id}", params: { employee: fields, confirm_same_person_email: true },
      as: :json, headers: headers(manager)
    expect(response).to have_http_status(:ok), response.body
  end

  def resend_by_email(actor, link, namespace: "client", **options)
    post "/api/v1/#{namespace}/employees/#{employee.id}/employee_app/resend", headers: headers(actor),
      params: { access_id: link.id, delivery: "email", **options }, as: :json
  end

  def refusals
    AuditLog.where(action: "employee_links#invite_refused_earlier_login", record_type: "employees", record_id: employee.id)
  end

  it "refuses a manager's email resend to their own login" do
    link, replaced = replaced_phone_login!
    edit_employee(first_name: "Casey", last_name: "Manager")
    edit_employee(email: "casey.manager@example.net")

    resend_by_email(manager, link, confirm_same_person_email: true)

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq(EmployeeLinks::Invite::DIFFERENT_LOGIN)
    expect(link.reload.claim_user_id).to be_nil
    expect(refusals.sole).to have_attributes(user_id: manager.id)
    expect(refusals.sole.metadata).to include("reason" => "different_login", "matched_login_id" => manager.id,
      "earlier_login_ids" => [ replaced.id ])
  end

  it "refuses a manager's email resend that would start a new sign-up at a fresh address" do
    link, = replaced_phone_login!
    edit_employee(email: "someone.new@example.net")

    resend_by_email(manager, link)

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq(EmployeeLinks::Invite::PHONE_LOGIN_REPLACED_CLIENT)
    expect(link.reload).to have_attributes(invite_email: nil, claim_user_id: nil)
    expect(refusals.sole.metadata).to include("reason" => "earlier_login_deactivated")
  end

  it "refuses to replace a phone login when the worker has another earlier login, and changes nothing" do
    link = phone_worker!
    phone_login = link.user
    other = create(:user, role: :client, company: company, name: "Riley Santos", email: "riley.work@example.net",
      clerk_id: "user_riley_work", invitation_status: "accepted")
    as_staff_in(company) do
      EmployeeAccountLink.create!(employee: employee, company: company, user: other, status: "revoked", activated_at: 1.month.ago)
    end
    allow(clerk).to receive(:delete_user)

    expect { replace!(link) }.to raise_error(EmployeeLinks::Error, EmployeeLinks::ReplacePhoneLogin::OTHER_LOGIN)

    expect(link.reload).to have_attributes(status: "active", user_id: phone_login.id)
    expect(phone_login.reload).to have_attributes(active: true, clerk_id: "user_phone_1", deactivation_reason: nil)
    expect(employee.employee_account_links.where(status: "invited")).to be_empty
    expect(clerk).not_to have_received(:revoke_user_sessions)
    expect(clerk).not_to have_received(:delete_user)
  end

  it "still lets Cornerstone staff send the new sign-up to the address on file" do
    link, = replaced_phone_login!
    edit_employee(email: "riley.new@example.net")

    resend_by_email(staff, link, namespace: "admin")

    expect(response).to have_http_status(:ok), response.body
    expect(link.reload).to have_attributes(invite_email: "riley.new@example.net", claim_user_id: nil)
    expect(AuditLog.where(action: "employee_links#invite_new_sign_up_by_staff", record_id: employee.id).last)
      .to have_attributes(user_id: staff.id)
  end
end
