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

    it "sends a re-invite to a fresh address back to the same login, so no new account can start" do
      link, worker_login = signed_up_worker!
      revoke(manager, link)
      edit_employee(manager, email: "someone.new@example.net")
      expect(notices.pluck(:recipient_email)).to eq([ "riley.own@example.net" ])

      reinvite = invite!(employee.reload, actor: manager)
      expect(reinvite).to have_attributes(path: "reactivate")
      expect(reinvite.link.claim_user_id).to eq(worker_login.id)

      post_activation(activation_params(employee, token: reinvite.token, email: "someone.new@example.net"))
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

    it "sends a re-invite back to that login, so a fresh address can't start a new sign-up" do
      link = claimed_link!
      revoke(manager, link)
      edit_employee(manager, email: "someone.new@example.net")
      expect(notices.pluck(:recipient_email)).to eq([ "riley.own@example.net" ])

      app_action(manager, "invite", delivery: "email")
      expect(response).to have_http_status(:ok), response.body
      reinvite_link = employee.employee_account_links.find_by!(status: "invited")
      expect(reinvite_link.claim_user_id).to eq(worker_login.id)
      expect(AuditLog.where(action: "employee_links#invite_kept_earlier_login", record_id: employee.id).sole)
        .to have_attributes(user_id: manager.id)

      # The emailed token isn't returned to the manager; a resend through the
      # service hands one to this spec.
      resent = as_staff_in(company) { EmployeeLinks::Resend.call(link: reinvite_link, actor: manager, delivery: "email") }
      expect(resent.path).to eq("claim")
      post_activation(activation_params(employee.reload, token: resent.token, email: "someone.new@example.net"))
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["next"]).to eq("sign_in")
      expect(User.where(email: "someone.new@example.net")).to be_empty
      expect(reinvite_link.reload).to have_attributes(status: "invited", user_id: nil)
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
