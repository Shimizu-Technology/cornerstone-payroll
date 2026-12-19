# frozen_string_literal: true

require "rails_helper"

# A worker whose app access was ended, and whose email on file then changed,
# keeps the login they had: a new invite goes back to it, the previous
# contact hears about the change, and nobody else's login or a new sign-up
# can take its place. Runs through the client manager's own endpoints with
# real token verification and the RLS guard.
RSpec.describe "Employee app re-invite after an email change", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company, name: "Example Diner") }
  let(:staff) { create(:user, role: :admin, company: company, clerk_id: "user_reinvite_staff") }
  let(:manager) do
    create(:user, role: :client, company: company, name: "Casey Manager", email: "casey.manager@example.net",
      clerk_id: "user_reinvite_manager").tap { |user| CompanyAssignment.create!(user: user, company: company) }
  end
  let(:employee) do
    create(:employee, company: company, first_name: "Riley", last_name: "Santos", email: "riley.own@example.net",
      date_of_birth: Date.new(1990, 4, 12))
  end
  let(:fresh_second_factor) { { fva: [ 0, 0 ], two_factor_enabled: true } }

  before { enable_employee_app!(company) }

  def headers(actor)
    bearer(actor.clerk_id).merge("X-Company-Id" => company.id.to_s)
  end

  def app_action(actor, action, **payload)
    post "/api/v1/client/employees/#{employee.id}/employee_app/#{action}", headers: headers(actor), params: payload, as: :json
  end

  def edit_employee(actor, **fields)
    patch "/api/v1/client/employees/#{employee.id}", params: { employee: fields, confirm_same_person_email: true },
      as: :json, headers: headers(actor)
    expect(response).to have_http_status(:ok), response.body
  end

  def revoke(actor, link)
    app_action(actor, "revoke", access_id: link.id, reason: "Left the diner")
    expect(response).to have_http_status(:ok), response.body
    expect(link.reload).to be_revoked
  end

  def notices
    EmployeeEmailChangeNotice.where(employee: employee).order(:id)
  end

  def claim(subject, params, **token_options)
    post "/api/v1/employee/links/claim", params: params.to_json,
      headers: bearer(subject, **token_options).merge("CONTENT_TYPE" => "application/json")
  end

  def signed_up_worker!
    invite = invite!(employee, actor: staff)
    post_activation(activation_params(employee, token: invite.token))
    expect_sign_up_started
    accept_clerk_invitation!("user_riley")
    get "/api/v1/auth/me", headers: bearer("user_riley")
    expect(response).to have_http_status(:ok)
    expect(invite.link.reload).to be_active
    [ invite.link, invite.link.user ]
  end

  describe "an employee-only login" do
    it "refuses a re-invite to the manager's own login after a rename and email change, and tells the previous contact" do
      link, worker_login = signed_up_worker!
      # A login can use another address than the one on file.
      worker_login.update_columns(email: "riley.login@example.net")

      revoke(manager, link)
      edit_employee(manager, first_name: "Casey", last_name: "Manager")
      edit_employee(manager, email: "casey.manager@example.net")

      expect(notices.pluck(:recipient_email)).to eq(%w[riley.own@example.net riley.login@example.net])
      expect(AuditLog.where(action: "employee_links#contact_email_changed").sole)
        .to have_attributes(user_id: manager.id, event_category: "security")

      app_action(manager, "invite", delivery: "email", confirm_same_person_email: true)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq(EmployeeLinks::Invite::DIFFERENT_LOGIN)
      expect(employee.employee_account_links.where(status: "invited")).to be_empty
      refusal = AuditLog.where(action: "employee_links#invite_refused_earlier_login", record_id: employee.id).sole
      expect(refusal).to have_attributes(user_id: manager.id, actor_type: "client_user")
      expect(refusal.metadata).to include("reason" => "different_login", "matched_login_id" => manager.id,
        "earlier_login_ids" => [ worker_login.id ])

      # Nothing is left for the manager's login to claim.
      clerk_account!("user_reinvite_manager", email: "casey.manager@example.net")
      claim("user_reinvite_manager", activation_params(employee.reload, token: "x" * 43), **fresh_second_factor)
      expect(response).to have_http_status(:not_found)
      expect(manager.reload.employee_account_links).to be_empty
    end

    it "refuses an emailed re-invite to a fresh address its login couldn't finish; a staff code goes back to that login" do
      link, worker_login = signed_up_worker!
      revoke(manager, link)
      edit_employee(manager, email: "someone.new@example.net")
      expect(notices.pluck(:recipient_email)).to eq([ "riley.own@example.net" ])

      app_action(manager, "invite", delivery: "email")
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq(EmployeeLinks::Invite::EMAIL_CANT_FINISH_CLIENT)
      expect(employee.employee_account_links.where(status: "invited")).to be_empty
      expect(AuditLog.where(action: "employee_links#invite_refused_earlier_login", record_id: employee.id).sole.metadata)
        .to include("reason" => "email_cant_finish", "earlier_login_ids" => [ worker_login.id ])

      reinvite = invite!(employee.reload, actor: staff, delivery: "code")
      expect(reinvite).to have_attributes(path: "reactivate")
      expect(reinvite.link.claim_user_id).to eq(worker_login.id)

      post_activation(activation_params(employee, code: reinvite.code, email: "someone.new@example.net"))
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["next"]).to eq("sign_in")
      expect(User.where(email: "someone.new@example.net")).to be_empty
      expect(reinvite.link.reload).to have_attributes(status: "invited", user_id: nil)
    end
  end

  describe "a client, supervisor or staff login" do
    let!(:worker_login) do
      create(:user, role: :client, company: company, name: "Riley Santos", email: "riley.own@example.net",
        clerk_id: "user_riley_client", invitation_status: "accepted")
    end

    def claimed_link!
      invite = invite!(employee, actor: staff, confirm_same_person_email: true)
      clerk_account!("user_riley_client", email: "riley.own@example.net")
      claim("user_riley_client", activation_params(employee, token: invite.token), **fresh_second_factor)
      expect(response).to have_http_status(:created), response.body
      invite.link.reload
    end

    it "refuses an emailed re-invite to a fresh address, and the same login finishes a staff-printed code" do
      link = claimed_link!
      revoke(manager, link)
      edit_employee(manager, email: "someone.new@example.net")
      expect(notices.pluck(:recipient_email)).to eq([ "riley.own@example.net" ])

      app_action(manager, "invite", delivery: "email")
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq(EmployeeLinks::Invite::EMAIL_CANT_FINISH_CLIENT)
      expect(employee.employee_account_links.where(status: "invited")).to be_empty
      expect { invite!(employee.reload, actor: staff) }
        .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeLinks::Invite::EMAIL_CANT_FINISH_STAFF)

      reinvite = invite!(employee.reload, actor: staff, delivery: "code")
      expect(reinvite).to have_attributes(path: "claim")
      expect(reinvite.link.claim_user_id).to eq(worker_login.id)
      expect(AuditLog.where(action: "employee_links#invite_kept_earlier_login", record_id: employee.id).sole)
        .to have_attributes(user_id: staff.id)

      # A fresh address can't start a new sign-up with it.
      post_activation(activation_params(employee, code: reinvite.code, email: "someone.new@example.net"))
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["next"]).to eq("sign_in")
      expect(User.where(email: "someone.new@example.net")).to be_empty

      # The same login finishes it, though its own email is still the old one.
      claim("user_riley_client", activation_params(employee, code: reinvite.code), **fresh_second_factor)
      expect(response).to have_http_status(:created), response.body
      expect(reinvite.link.reload).to have_attributes(status: "active", user_id: worker_login.id)
    end

    it "finishes an emailed re-invite at that login's own address" do
      link = claimed_link!
      revoke(manager, link)

      reinvite = invite!(employee.reload, actor: staff, confirm_same_person_email: true)
      expect(reinvite).to have_attributes(path: "claim")
      expect(reinvite.link.claim_user_id).to eq(worker_login.id)

      claim("user_riley_client", activation_params(employee, token: reinvite.token), **fresh_second_factor)
      expect(response).to have_http_status(:created), response.body
      expect(reinvite.link.reload).to have_attributes(status: "active", user_id: worker_login.id)
    end
  end

  describe "a refused resend" do
    it "leaves the earlier sign-up and its Clerk invitation as they were" do
      invite = invite!(employee, actor: staff)
      post_activation(activation_params(employee, token: invite.token))
      expect_sign_up_started
      pending_login = invite.link.reload.user
      expect(pending_login).to have_attributes(clerk_invitation_id: "inv_1")
      nonce = pending_login.invite_nonce_digest
      # The person also had another login on this record, which uses another address.
      other = create(:user, role: :client, company: company, name: "Riley Santos", email: "riley.work@example.net",
        clerk_id: "user_riley_work", invitation_status: "accepted")
      as_staff_in(company) do
        EmployeeAccountLink.create!(employee: employee, company: company, user: other, status: "revoked", activated_at: 1.month.ago)
      end
      allow(clerk).to receive(:revoke_invitation)
      allow(clerk).to receive(:users_with_email)
      allow(clerk).to receive(:delete_user)

      expect { as_staff_in(company) { EmployeeLinks::Resend.call(link: invite.link.reload, actor: manager, delivery: "email") } }
        .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeLinks::Invite::EMAIL_CANT_FINISH_CLIENT)

      expect do
        as_staff_in(company) do
          EmployeeLinks::ResetSignUp.call(link: invite.link.reload, actor: staff, reason: "Signed up on a shared phone",
            delivery: "email")
        end
      end.to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeLinks::Invite::EMAIL_CANT_FINISH_STAFF)

      expect(clerk).not_to have_received(:revoke_invitation)
      expect(clerk).not_to have_received(:users_with_email)
      expect(clerk).not_to have_received(:delete_user)
      expect(pending_login.reload).to have_attributes(clerk_invitation_id: "inv_1", invite_nonce_digest: nonce)
      expect(invite.link.reload).to have_attributes(invite_generation: 1, sign_up_reset_requested_at: nil, status: "invited")
    end
  end

  describe "flows that keep working" do
    it "lets a manager fix the email before anyone signed up, and the new address signs up" do
      invite = invite!(employee, actor: staff)
      edit_employee(manager, email: "riley.fixed@example.net")
      expect(notices.pluck(:recipient_email)).to eq([ "riley.own@example.net" ])

      app_action(manager, "resend", access_id: invite.link.id, delivery: "email")
      expect(response).to have_http_status(:ok), response.body
      resent = as_staff_in(company) { EmployeeLinks::Resend.call(link: invite.link.reload, actor: manager, delivery: "email") }
      expect(resent.path).to eq("sign_up")

      post_activation(activation_params(employee.reload, token: resent.token, email: "riley.fixed@example.net"))
      expect_sign_up_started
    end

    it "keeps a first invite from a manager on the new sign-up path" do
      app_action(manager, "invite", delivery: "email")
      expect(response).to have_http_status(:ok), response.body
      expect(employee.employee_account_links.sole).to have_attributes(status: "invited", claim_user_id: nil)
    end
  end
end
