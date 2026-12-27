# frozen_string_literal: true

require "rails_helper"

# Invite on one person's row (the employee app list and "Who has signed up").
# The row starts a one-person group through the same invite service as
# "Invite everyone": its limits, its request key against repeat taps, and its
# background send. Nothing here sends a real email. Fictional people only.
RSpec.describe "Employee app invite from one row", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization, name: "Example Bookkeeping") }
  let(:company) { create(:company, organization: organization, name: "Starfruit Lane Kitchen") }
  let(:other_company) { create(:company, name: "Other Example Cafe") }
  let(:staff) { create(:user, company: company, organization: organization, role: :admin, clerk_id: "user_row_staff") }
  let(:manager) { client_user("user_row_manager") }
  let(:viewer) { client_user("user_row_viewer", client_access_level: "viewer") }
  let(:outsider) do
    create(:user, company: other_company, role: :client, clerk_id: "user_row_outsider").tap do |user|
      CompanyAssignment.create!(user: user, company: other_company)
    end
  end

  def client_user(clerk_id, **attributes)
    create(:user, company: company, organization: organization, role: :client, clerk_id: clerk_id, **attributes).tap do |user|
      CompanyAssignment.create!(user: user, company: company)
    end
  end

  def rollout_path(actor, target = company)
    "/api/v1/#{actor.client? ? 'client' : 'admin'}/employee_app_rollout/#{target.id}"
  end

  def headers(actor, target = company)
    bearer(actor.clerk_id).merge("X-Company-Id" => target.id.to_s)
  end

  def invite_row(actor, person, key: SecureRandom.uuid, target: company)
    post "#{rollout_path(actor, target)}/invite", headers: headers(actor, target),
      params: { employee_ids: [ person.id ], delivery: "email", request_key: key }, as: :json
  end

  def outcome_of(actor, batch_id)
    perform_enqueued_jobs
    get "#{rollout_path(actor)}/batches/#{batch_id}", headers: headers(actor)
    response.parsed_body.dig("data", "results").sole
  end

  def row_for(actor, person)
    get rollout_path(actor), headers: headers(actor)
    response.parsed_body.dig("data", "people").find { |row| row["id"] == person.id }
  end

  def worker(first_name, **attributes)
    create(:employee, company: company, first_name: first_name, last_name: "Example",
      email: "#{first_name.downcase}@example.test", phone: "671-555-0101", **attributes)
  end

  before do
    allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
  end

  context "with the employee app on" do
    before { enable_employee_app!(company) }

    it "queues a first invite, then reports it sent once the background send finishes" do
      person = worker("Mia")
      expect(row_for(manager, person)).to include("state" => "not_invited", "can_invite" => true)

      invite_row(manager, person)
      expect(response).to have_http_status(:accepted)
      batch = response.parsed_body["data"]
      # Queued, not sent: nothing has gone out yet.
      expect(batch).to include("state" => "running", "total" => 1, "done" => 0, "sent" => 0)
      expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)

      expect(outcome_of(manager, batch["id"])).to include("id" => person.id, "outcome" => "sent")
      expect(EmployeeLinks::InviteEmail).to have_received(:deliver).once
      expect(row_for(manager, person)).to include("state" => "invited", "can_invite" => false)
    end

    it "sends one invite for two quick taps" do
      person = worker("Kai")
      key = SecureRandom.uuid

      invite_row(manager, person, key: key)
      expect(response).to have_http_status(:accepted)
      first = response.parsed_body.dig("data", "id")
      invite_row(manager, person, key: key)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "id")).to eq(first)

      perform_enqueued_jobs
      expect(EmployeeLinks::InviteEmail).to have_received(:deliver).once
      expect(EmployeeAccountLink.where(employee: person).count).to eq(1)
    end

    it "explains each person it can't invite, in the row's words, and sends nothing" do
      invited = worker("Lani")
      EmployeeLinks::Invite.call(employee: invited, actor: manager, delivery: "email")
      no_email = worker("Noa", email: nil)
      phone_only = worker("Pika", email: nil, phone: "671-555-0199")
      signed_up = worker("Sina")
      EmployeeAccountLink.create!(company: company, employee: signed_up,
        user: create(:user, company: company, organization: organization, role: :portal_employee, email: "sina@example.test"),
        status: "active", activated_at: 1.day.ago)
      former = worker("Tama", status: "terminated", termination_date: Date.new(2026, 12, 1))

      # The list never offers Invite on these rows.
      expect(row_for(manager, invited)).to include("state" => "invited", "can_invite" => false)
      expect(row_for(manager, no_email)).to include("state" => "missing_email", "can_invite" => false, "email_problem" => "missing")
      expect(row_for(manager, phone_only)).to include("state" => "missing_email", "can_invite" => false)
      expect(row_for(manager, signed_up)).to include("state" => "set_up", "can_invite" => false)
      expect(row_for(manager, former)).to be_nil

      # Sent anyway (an old page), each one comes back with a reason and no email.
      expected = {
        invited => "This employee already has an invite. Resend it instead.",
        signed_up => "This employee already has employee app access",
        former => "Only active employees can be invited"
      }
      expected.each do |person, message|
        invite_row(manager, person)
        expect(response).to have_http_status(:accepted)
        result = outcome_of(manager, response.parsed_body.dig("data", "id"))
        expect(result).to include("outcome" => "error")
        expect(result["message"]).to include(message)
      end
      [ no_email, phone_only ].each do |person|
        invite_row(manager, person)
        expect(response).to have_http_status(:accepted)
        expect(outcome_of(manager, response.parsed_body.dig("data", "id"))).to include("outcome" => "error")
      end
      expect(EmployeeAccountLink.where(employee: [ no_email, phone_only, former ])).to be_empty
      # Only Lani's first invite, made above, was ever emailed.
      expect(EmployeeLinks::InviteEmail).to have_received(:deliver).once
    end

    it "refuses view-only people, View As and another company" do
      person = worker("Ola")

      invite_row(viewer, person)
      expect(response).to have_http_status(:forbidden)

      invite_row(outsider, person, target: other_company)
      expect(response).to have_http_status(:accepted).or have_http_status(:unprocessable_content)
      # Another company's group never names or touches this worker.
      perform_enqueued_jobs
      expect(EmployeeAccountLink.where(employee: person)).to be_empty
      invite_row(outsider, person)
      expect(response.status).to be_in([ 403, 404 ])

      support = create(:user, company: company, organization: organization, role: :super_admin, view_as_allowed: true,
        clerk_id: "user_row_support", name: "Support Example")
      saved = ENV["REQUIRE_MFA"]
      ENV["REQUIRE_MFA"] = "true"
      begin
        auth = bearer(support.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true)
        post "/api/v1/auth/view_as", params: { target_type: "client", target_id: manager.id, reason: "Check an invite question" },
          headers: auth.merge("X-Company-Id" => company.id.to_s), as: :json
        expect(response).to have_http_status(:created), response.body
        post "#{rollout_path(manager)}/invite", as: :json,
          headers: auth.merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"), "X-Company-Id" => company.id.to_s),
          params: { employee_ids: [ person.id ], delivery: "email", request_key: SecureRandom.uuid }
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).to include("code" => "view_as_read_only")
      ensure
        ENV["REQUIRE_MFA"] = saved
      end

      perform_enqueued_jobs
      expect(EmployeeAccountLink.where(employee: person)).to be_empty
      expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
    end

    it "shows no Invite to a support session: View As or Clerk's Sign in as" do
      person = worker("Ika")
      get rollout_path(manager), headers: headers(manager)
      expect(response.parsed_body["data"]).to include("can_manage_invites" => true)

      # Sign in as: the Clerk token carries an act claim.
      get rollout_path(staff), headers: bearer(staff.clerk_id, act: { "sub" => "user_row_support" }).merge("X-Company-Id" => company.id.to_s)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["data"]).to include("can_manage_invites" => false)
      get "/api/v1/admin/employees/#{person.id}/employee_app",
        headers: bearer(staff.clerk_id, act: { "sub" => "user_row_support" }).merge("X-Company-Id" => company.id.to_s)
      expect(response.parsed_body.dig("data", "can_manage_invites")).to be(false)

      support = create(:user, company: company, organization: organization, role: :super_admin, view_as_allowed: true,
        clerk_id: "user_row_support_look", name: "Support Example")
      saved = ENV["REQUIRE_MFA"]
      ENV["REQUIRE_MFA"] = "true"
      begin
        auth = bearer(support.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true)
        post "/api/v1/auth/view_as", params: { target_type: "client", target_id: manager.id, reason: "Check an invite question" },
          headers: auth.merge("X-Company-Id" => company.id.to_s), as: :json
        expect(response).to have_http_status(:created), response.body
        get rollout_path(manager), headers: auth.merge(ViewAsGrant::HEADER => response.parsed_body.fetch("token"), "X-Company-Id" => company.id.to_s)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["data"]).to include("can_manage_invites" => false)
      ensure
        ENV["REQUIRE_MFA"] = saved
      end
      expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
    end

    it "lets firm staff invite from a row too" do
      person = worker("Rua")
      invite_row(staff, person)
      expect(response).to have_http_status(:accepted)
      expect(outcome_of(staff, response.parsed_body.dig("data", "id"))).to include("outcome" => "sent")
    end
  end

  it "refuses a row invite while the employee app is off, and never turns it on" do
    person = worker("Vai")
    invite_row(manager, person)

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq(EmployeeAppRolloutActions::APP_OFF)
    expect(EmployeeAccountLink.new(company: company).portal_enabled?).to be(false)
    expect(enqueued_jobs).to be_empty
    expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
  end
end
