# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Employee app rollout administration", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company, name: "Example Bakery") }
  let(:other_company) { create(:company, organization: company.organization, name: "Example Bookshop") }
  let(:staff) { create(:user, company: company, role: :admin, clerk_id: "user_rollout_staff") }
  let(:client) do
    create(:user, company: company, role: :client, clerk_id: "user_rollout_client").tap do |user|
      CompanyAssignment.create!(user: user, company: company)
    end
  end
  let(:outsider) do
    create(:user, company: other_company, role: :client, clerk_id: "user_rollout_outsider").tap do |user|
      CompanyAssignment.create!(user: user, company: other_company)
    end
  end
  let(:employee) do
    create(:employee, company: company, first_name: "Sample", last_name: "Worker",
      email: "worker@example.test", phone: "671-555-0101", date_of_birth: Date.new(1991, 1, 2))
  end

  def rollout_path(actor, target: company)
    "/api/v1/#{actor.client? ? 'client' : 'admin'}/employee_app_rollout/#{target.id}"
  end

  def panel_path(actor)
    "/api/v1/#{actor.client? ? 'client' : 'admin'}/employees/#{employee.id}/employee_app"
  end

  def headers(actor, target: actor.company)
    bearer(actor.clerk_id).merge("X-Company-Id" => target.id.to_s)
  end

  def mutate(actor, action, target: actor.company, **payload)
    post "#{panel_path(actor)}/#{action}", headers: headers(actor, target: target), params: payload, as: :json
  end

  def invite_wave(actor, ids, delivery: "code", target: actor.company)
    post "#{rollout_path(actor, target: target)}/invite", headers: headers(actor, target: target),
      params: { employee_ids: ids, delivery: delivery }, as: :json
  end

  # An email group goes out in the background: start it, run its job, and
  # leave the finished group's progress as the response.
  def email_wave(actor, ids, target: actor.company, path: "invite")
    perform_enqueued_jobs do
      post "#{rollout_path(actor, target: target)}/#{path}", headers: headers(actor, target: target),
        params: { employee_ids: ids, delivery: "email", request_key: SecureRandom.uuid }, as: :json
    end
    return unless response.status == 202

    get "#{rollout_path(actor, target: target)}/batches/#{data.fetch('id')}", headers: headers(actor, target: target)
  end

  def get_panel(actor)
    get panel_path(actor), headers: headers(actor)
  end

  def data
    response.parsed_body.fetch("data")
  end

  it "shows both screens while off and refuses single and wave invites" do
    [ staff, client ].each do |actor|
      get_panel(actor)
      expect(response).to have_http_status(:ok)
      expect(data).to include("enabled" => false, "status" => "not_invited")

      get rollout_path(actor), headers: headers(actor)
      expect(response).to have_http_status(:ok)
      expect(data).to include("enabled" => false)
      expect(data["counts"]["ready_to_invite"]).to eq(1)

      mutate(actor, "invite", delivery: "code")
      expect(response).to have_http_status(:unprocessable_content)

      post "#{rollout_path(actor)}/invite", headers: headers(actor), params: { employee_ids: [ employee.id ], delivery: "email" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
    end
    expect(employee.employee_account_links).to be_empty
  end

  it "holds every invite while the company's web address is on but not live, in plain words for each audience" do
    company.update_columns(subdomain_slug: "example-bakery")
    enable_employee_app!(company, subdomain: true)
    allow(EmployeeLinks::SubdomainReadiness).to receive(:ready?).with(company).and_return(false)

    mutate(staff, "invite", delivery: "code")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to eq("error" => EmployeeLinks::AppUrl::NOT_LIVE)
    invite_wave(staff, [ employee.id ], delivery: "email")
    expect(response.parsed_body).to eq("error" => EmployeeLinks::AppUrl::NOT_LIVE)

    invite_wave(client, [ employee.id ], delivery: "email")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to eq("error" => EmployeeLinks::AppUrl::NOT_LIVE_FOR_CLIENT)
    expect(employee.employee_account_links).to be_empty
  end

  it "words a per-row refusal for the audience when the address stops being live mid-wave" do
    company.update_columns(subdomain_slug: "example-bakery")
    enable_employee_app!(company, subdomain: true)
    # Live for the wave's check, not by the time the row's invite checks again.
    allow(EmployeeLinks::SubdomainReadiness).to receive(:ready?).with(company).and_return(true, false, true, false)

    # Email groups go out in the background (#1254); the row's result carries the refusal.
    email_wave(client, [ employee.id ])
    expect(response).to have_http_status(:ok), response.body
    expect(data["results"]).to eq([ { "id" => employee.id, "name" => employee.display_name, "outcome" => "error",
      "message" => EmployeeLinks::AppUrl::NOT_LIVE_FOR_CLIENT } ])

    email_wave(staff, [ employee.id ])
    expect(data["results"].sole).to include("outcome" => "error", "message" => EmployeeLinks::AppUrl::NOT_LIVE)
    # A client looking at the group staff started reads it in their own words.
    get "#{rollout_path(client)}/batches/#{data.fetch('id')}", headers: headers(client)
    expect(data["results"].sole).to include("outcome" => "error", "message" => EmployeeLinks::AppUrl::NOT_LIVE_FOR_CLIENT)
    expect(employee.employee_account_links).to be_empty
  end

  it "prints the address it checked before issuing, even if that check expires meanwhile" do
    company.update_columns(subdomain_slug: "example-bakery")
    enable_employee_app!(company, subdomain: true)
    # Live for the request's check and the invite's, then the remembered answer lapses.
    allow(EmployeeLinks::SubdomainReadiness).to receive(:ready?).with(company).and_return(true, true, false)

    mutate(staff, "invite", delivery: "code")
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("print", "url")).to eq("https://example-bakery.shimizu-technology.com/activate")
  end

  context "with a fictional enabled company" do
    before { enable_employee_app!(company) }

    it "lets staff invite and resend with one-time printed codes and audited delivery" do
      mutate(staff, "invite", delivery: "code")

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      first_code = response.parsed_body.dig("print", "code")
      expect(first_code.length).to eq(10)
      # The sheet mentions a phone number only where the company allows one.
      expect(response.parsed_body.dig("print", "phone_sign_in")).to be(false)
      expect(response.parsed_body.dig("print", "url")).to eq("#{EmployeeLinkHelpers::APP_URL}/activate")
      expect(data).to include("status" => "invited", "staff_actions" => staff.staff_member?)

      access = employee.employee_account_links.sole
      expect(access.invite_code_digest).to eq(EmployeeAccountLink.code_digest(first_code))
      expect(link_audits(access, "invited").sole).to have_attributes(user_id: staff.id, company_id: company.id)
      expect(link_audits(access, "invited").sole.metadata).to include("delivery" => "code")

      get_panel(staff)
      expect(response.body).not_to include(first_code, "invite_code_digest")
      expect(response.parsed_body).not_to have_key("print")

      mutate(staff, "resend", access_id: access.id, delivery: "code")
      expect(response).to have_http_status(:ok)
      next_code = response.parsed_body.dig("print", "code")
      expect(next_code).not_to eq(first_code)
      expect(access.reload.invite_code_digest).to eq(EmployeeAccountLink.code_digest(next_code))
      audit = link_audits(access, "invite_resent").sole
      expect(audit.user_id).to eq(staff.id)
      expect(audit.metadata.to_json).not_to include(first_code, next_code)
    end

    it "refuses every printed-code request from a client manager with a plain 403, even past the UI" do
      no_email = create(:employee, company: company, email: nil)
      get rollout_path(client), headers: headers(client)
      expect(data).to include("can_manage_invites" => true, "can_print_codes" => false)
      get_panel(client)
      expect(data).to include("can_print_codes" => false, "staff_actions" => false)

      mutate(client, "invite", delivery: "code")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq("error" => EmployeeLinks::STAFF_CODES_ONLY)

      invite_wave(client, [ employee.id, no_email.id ], delivery: "code")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq("error" => EmployeeLinks::STAFF_CODES_ONLY)
      expect(EmployeeAccountLink.where(company: company)).to be_empty

      # Reprinting or resetting a code staff already printed.
      access = invite!(employee, actor: staff, delivery: "code").link
      mutate(client, "resend", access_id: access.id, delivery: "code")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq("error" => EmployeeLinks::STAFF_CODES_ONLY)
      mutate(client, "reset_sign_up", access_id: access.id, delivery: "code", reason: "Lost the paper")
      expect(response).to have_http_status(:forbidden)
      expect(access.reload).to have_attributes(invite_generation: 1, invited_by_id: staff.id)
      expect(AuditLog.where(record_type: EmployeeLinks::AUDIT_RECORD_TYPE, user_id: client.id)).to be_empty

      # The services refuse too, whatever calls them.
      expect { invite!(no_email, actor: client, delivery: "code") }
        .to raise_error(EmployeeLinks::Forbidden, EmployeeLinks::STAFF_CODES_ONLY)
      expect { as_staff_in(company) { EmployeeLinks::Resend.call(link: access, actor: client, delivery: "code") } }
        .to raise_error(EmployeeLinks::Forbidden, EmployeeLinks::STAFF_CODES_ONLY)

      get rollout_path(staff), headers: headers(staff)
      expect(data).to include("can_print_codes" => true)
    end

    it "sends a client's email invite only to the address on file" do
      allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)

      mutate(client, "invite", delivery: "email", email: "someone.else@example.test")
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq(EmployeeAppRolloutActions::EMAIL_ON_FILE_ONLY)
      post "#{rollout_path(client)}/invite", headers: headers(client),
        params: { employee_ids: [ employee.id ], delivery: "email", email: "someone.else@example.test" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(employee.employee_account_links).to be_empty
      expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)

      mutate(client, "invite", delivery: "email", email: "Worker@Example.test")
      expect(response).to have_http_status(:ok)
      expect(employee.employee_account_links.sole.invite_email).to eq("worker@example.test")
      expect(EmployeeLinks::InviteEmail).to have_received(:deliver).once
    end

    %i[staff client].each do |who|
      it "lets #{who} send email and reports the delivery result without returning the secret" do
        actor = public_send(who)
        allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)
        mutate(actor, "invite", delivery: "email")

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.keys).to match_array(%w[data email_status])
        expect(response.parsed_body["email_status"]).to eq("sent")
        access = employee.employee_account_links.sole
        expect(link_audits(access, "invited").sole.metadata).to include("delivery" => "email")
        expect(access.invite_email).to eq(employee.email)

        allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:failed)
        mutate(actor, "resend", access_id: access.id, delivery: "email")
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["email_status"]).to eq("failed")
        expect(link_audits(access, "invite_resent").sole.user_id).to eq(actor.id)
      end

      it "lets #{who} invite a wave and reports unavailable and undelivered rows individually" do
        actor = public_send(who)
        no_email = create(:employee, company: company, email: nil)
        other = create(:employee, company: other_company)
        allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:failed)
        email_wave(actor, [ other.id, employee.id, no_email.id, employee.id ])

        expect(response).to have_http_status(:ok)
        expect(data).to include("state" => "finished", "total" => 3, "done" => 3, "sent" => 0, "problems" => 3)
        expect(data["results"]).to eq([
          { "id" => other.id, "name" => "Employee", "outcome" => "error", "message" => "Employee not found in this company." },
          { "id" => employee.id, "name" => employee.display_name, "outcome" => "failed" },
          { "id" => no_email.id, "name" => no_email.display_name, "outcome" => "error", "message" => "Email is required to send an email invite" }
        ])
        expect(link_audits(employee.employee_account_links.sole, "invited").sole.user_id).to eq(actor.id)
        expect(other.employee_account_links).to be_empty

        post "#{rollout_path(actor)}/invite", headers: headers(actor),
          params: { employee_ids: [ no_email.id ], delivery: "code" }, as: :json
        if actor.staff_member?
          expect(response).to have_http_status(:ok)
          expect(data.sole.dig("print", "code").length).to eq(10)
          expect(link_audits(no_email.employee_account_links.sole, "invited").sole.user_id).to eq(actor.id)
        else
          expect(response).to have_http_status(:forbidden)
          expect(no_email.employee_account_links).to be_empty
        end
      end
    end

    it "gives an assigned accountant without Client management read-only rollout access" do
      accountant = create(:user, company: other_company, role: :accountant, clerk_id: "user_rollout_accountant")
      create(:company_assignment, user: accountant, company: company, client_management: false)

      get rollout_path(accountant), headers: headers(accountant, target: company)
      expect(response).to have_http_status(:ok)
      expect(data).to include("enabled" => true, "can_manage_invites" => false)

      mutate(accountant, "invite", target: company, delivery: "code")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["error"]).to eq(StaffRolePolicy.error_message(:manage_client_configuration))
      invite_wave(accountant, [ employee.id ], target: company)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["error"]).to eq(StaffRolePolicy.error_message(:manage_client_configuration))
      expect(employee.employee_account_links).to be_empty
    end

    it "rejects empty, oversized, or malformed waves before inviting any employee" do
      invalid_waves = [ [], Array.new(26, employee.id), [ employee.id, "2x" ], [ employee.id, 0 ],
        [ employee.id, -1 ], [ employee.id, "9223372036854775808" ], [ employee.id, { id: employee.id } ] ]
      invalid_waves.each do |ids|
        invite_wave(staff, ids)
        expect(response).to have_http_status(:unprocessable_content), ids.inspect
        expect(response.parsed_body["error"]).to eq("Select between 1 and 25 employees.")
      end
      expect(employee.employee_account_links).to be_empty
    end

    it "keeps the original credential when a later wave includes an already-invited employee" do
      invite_wave(staff, [ employee.id ])
      expect(response).to have_http_status(:ok)
      first_code = data.sole.fetch("print").fetch("code")
      access = employee.employee_account_links.sole
      next_employee = create(:employee, company: company)

      invite_wave(staff, [ employee.id, next_employee.id ])
      expect(response).to have_http_status(:ok)
      expect(data.first).to eq("id" => employee.id, "error" => "This employee already has an invite. Resend it instead.")
      expect(data.last).to include("id" => next_employee.id, "print" => include("code" => be_present))
      expect(employee.employee_account_links.reload.sole).to have_attributes(id: access.id, invite_generation: 1,
        invite_code_digest: EmployeeAccountLink.code_digest(first_code))
      expect(link_audits(access, "invited").size).to eq(1)
    end

    context "with outbound email restricted to demo recipients" do
      let(:company) { create_demo_company(organization: create(:organization)) }

      it "reports a DemoOutbound refusal for the row and continues checking the wave" do
        # Demo workspaces normally keep the app off. Open only that feature gate
        # to exercise the delivery guard behind it.
        allow_any_instance_of(CompanyFeatures).to receive(:employee_portal_enabled?).and_return(true)
        other = create(:employee, company: other_company)
        allow(DemoOutbound).to receive(:allowlist).and_return(Set.new)
        allow(DemoOutbound).to receive(:permit?).and_call_original
        allow(EmployeeLinks::InviteEmail).to receive(:deliver).and_return(:sent)

        email_wave(staff, [ employee.id, other.id ])

        expect(response).to have_http_status(:ok), response.body
        expect(data["results"]).to eq([
          { "id" => employee.id, "name" => employee.display_name, "outcome" => "error", "message" => Company::DEMO_RECIPIENT_REFUSED_MESSAGE },
          { "id" => other.id, "name" => "Employee", "outcome" => "error", "message" => "Employee not found in this company." }
        ])
        expect(DemoOutbound).to have_received(:permit?).with(company: company, email: employee.email, channel: "employee_link_invite")
        expect(employee.employee_account_links).to be_empty
        expect(EmployeeLinks::InviteEmail).not_to have_received(:deliver)
      end
    end

    it "refuses to resend or reset an existing invitation after the app is turned off" do
      access = invite!(employee, actor: staff, delivery: "code").link
      company.client_operating_profiles.sole.update_columns(employee_portal_enabled: false)

      mutate(client, "resend", access_id: access.id, delivery: "code")
      expect(response).to have_http_status(:unprocessable_content)
      mutate(staff, "reset_sign_up", access_id: access.id, delivery: "code", reason: "Test reason")
      expect(response).to have_http_status(:unprocessable_content)
      expect(access.reload).to have_attributes(status: "invited", invite_generation: 1)
      expect(link_audits(access, "invite_resent")).to be_empty
      expect(link_audits(access, "sign_up_reset_started")).to be_empty
    end

    it "returns 404 for another company's employee and rollout" do
      access = invite!(employee, actor: staff, delivery: "code").link
      get_panel(outsider)
      expect(response).to have_http_status(:not_found)
      %w[invite resend unlock revoke reset_sign_up].each do |action|
        mutate(outsider, action, access_id: access.id, delivery: "code", reason: "Test reason")
        expect(response).to have_http_status(:not_found), action
      end
      get rollout_path(outsider), headers: headers(outsider)
      expect(response).to have_http_status(:not_found)
      post "#{rollout_path(outsider)}/invite", headers: headers(outsider),
        params: { employee_ids: [ employee.id ], delivery: "code" }, as: :json
      expect(response).to have_http_status(:not_found)
      expect(access.reload).to be_invited
    end

    it "keeps resetting a sign-up staff-only for an otherwise authorized client" do
      access = invite!(employee, actor: staff, delivery: "code").link
      mutate(client, "reset_sign_up", access_id: access.id, delivery: "code", reason: "Test reason")
      expect(response).to have_http_status(:forbidden)
      mutate(client, "reset_sign_up", access_id: access.id, delivery: "email", reason: "Test reason")
      expect(response).to have_http_status(:forbidden)
      expect(access.reload).to have_attributes(status: "invited", invite_generation: 1)
      expect(AuditLog.where(record_type: EmployeeLinks::AUDIT_RECORD_TYPE, user_id: client.id)).to be_empty
    end

    it "lets a client manager unlock a sign-up and turn off app access with a reason" do
      access = invite!(employee, actor: staff, delivery: "email").link
      access.update!(failed_activation_attempts: 5, activation_locked_at: Time.current, activation_locked_until: 24.hours.from_now)
      get_panel(client)
      expect(data).to include("status" => "locked", "can_unlock" => true, "can_revoke" => true, "staff_actions" => false)

      mutate(client, "unlock", access_id: access.id)
      expect(response).to have_http_status(:ok)
      expect(data["status"]).to eq("invited")
      expect(link_audits(access, "activation_unlocked").sole.user_id).to eq(client.id)

      mutate(client, "revoke", access_id: access.id, reason: "  ")
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Give a reason for ending this employee's app access")
      expect(access.reload).to be_invited
      mutate(client, "revoke", access_id: access.id, reason: "Left the restaurant")
      expect(response).to have_http_status(:ok)
      expect(data["status"]).to eq("revoked")
      audit = link_audits(access, "revoked").sole
      expect(audit).to have_attributes(user_id: client.id, event_category: "security")
      expect(audit.metadata).to include("reason" => "Left the restaurant")
      expect(access.reload).to have_attributes(revoked_by_id: client.id, revoked_reason: "Left the restaurant")
    end

    it "turns off a signed-up employee's login and leaves re-inviting them to staff" do
      access = invite!(employee, actor: staff, delivery: "email").link
      login = create(:user, company: company, role: :portal_employee, clerk_id: "user_rollout_worker", email: employee.email)
      access.update_columns(status: "active", user_id: login.id, activated_at: Time.current, invite_token_digest: nil)
      get_panel(client)
      expect(data).to include("can_revoke" => true, "reinvite_needs_staff" => true)

      mutate(client, "revoke", access_id: access.id, reason: "R" * 501)
      expect(response.parsed_body["error"]).to eq("Keep the reason under 500 characters")
      mutate(client, "revoke", access_id: access.id, reason: "Lost phone")
      expect(response).to have_http_status(:ok)
      expect(login.reload).to have_attributes(active: false, deactivation_reason: "last_employee_link_closed")

      mutate(client, "invite", delivery: "email", confirm_same_person_email: true)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include(EmployeeContactValidator::CLIENT_GENERIC_LOGIN_EMAIL_ERROR)
    end

    it "keeps a client manager's own payroll login on when they turn off its employee app link" do
      access = invite!(employee, actor: staff, delivery: "email").link
      access.update_columns(status: "active", user_id: client.id, activated_at: Time.current, invite_token_digest: nil)

      mutate(client, "revoke", access_id: access.id, reason: "Not using the app")
      expect(response).to have_http_status(:ok)
      expect(client.reload).to be_active
    end

    it "leaves ending a former employee's pay stub and tax form access to staff" do
      access = invite!(employee, actor: staff, delivery: "email").link
      login = create(:user, company: company, role: :portal_employee, clerk_id: "user_rollout_former", email: employee.email)
      access.update_columns(status: "former", user_id: login.id, activated_at: 1.year.ago, former_at: 1.day.ago,
        former_access_until: 3.years.from_now, invite_token_digest: nil)
      get_panel(client)
      expect(data).to include("can_revoke" => false)

      mutate(client, "revoke", access_id: access.id, reason: "Left")
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["error"]).to eq(EmployeeLinks::Revoke::FORMER_STAFF_ONLY)
      expect(access.reload).to be_former
      mutate(staff, "revoke", access_id: access.id, reason: "Requested by the former employee")
      expect(response).to have_http_status(:ok)
      expect(access.reload).to be_revoked
    end

    it "refuses unlock and turn-off to an assigned accountant without Client management" do
      accountant = create(:user, company: other_company, role: :accountant, clerk_id: "user_rollout_accountant2")
      create(:company_assignment, user: accountant, company: company, client_management: false)
      access = invite!(employee, actor: staff, delivery: "email").link
      access.update!(failed_activation_attempts: 5, activation_locked_at: Time.current, activation_locked_until: 24.hours.from_now)

      %w[unlock revoke].each do |action|
        mutate(accountant, action, target: company, access_id: access.id, reason: "Test reason")
        expect(response).to have_http_status(:forbidden), action
      end
      expect(access.reload).to have_attributes(status: "invited", failed_activation_attempts: 5)
    end

    it "refuses unlock and turn-off to a client viewer and to another company's manager" do
      viewer = create(:user, company: company, role: :client, clerk_id: "user_rollout_viewer", client_access_level: "viewer")
      CompanyAssignment.create!(user: viewer, company: company)
      access = invite!(employee, actor: staff, delivery: "email").link
      access.update!(failed_activation_attempts: 5, activation_locked_at: Time.current, activation_locked_until: 24.hours.from_now)
      get_panel(viewer)
      expect(data).to include("can_unlock" => false, "can_revoke" => false)

      %w[unlock revoke].each do |action|
        mutate(viewer, action, access_id: access.id, reason: "Test reason")
        expect(response).to have_http_status(:forbidden), action

        post "/api/v1/client/employees/#{employee.id}/employee_app/#{action}", headers: headers(outsider),
          params: { access_id: access.id, reason: "Test reason" }, as: :json
        expect(response).to have_http_status(:not_found), action
        post "/api/v1/client/employees/#{employee.id}/employee_app/#{action}", headers: headers(outsider, target: company),
          params: { access_id: access.id, reason: "Test reason" }, as: :json
        expect(response.status).to be_in([ 403, 404 ]), action
      end
      expect(access.reload).to have_attributes(status: "invited", failed_activation_attempts: 5)
      expect(AuditLog.where(record_type: EmployeeLinks::AUDIT_RECORD_TYPE, user_id: [ viewer.id, outsider.id ])).to be_empty
      expect { EmployeeLinks::Unlock.call(link: access, actor: outsider) }.to raise_error(EmployeeLinks::Forbidden)
      expect { EmployeeLinks::Revoke.call(link: access, actor: viewer, reason: "Test") }.to raise_error(EmployeeLinks::Forbidden)
    end

    it "unlocks and revokes through their staff services" do
      access = invite!(employee, actor: staff, delivery: "code").link
      access.update!(failed_activation_attempts: 5, activation_locked_at: Time.current, activation_locked_until: 24.hours.from_now)
      get_panel(staff)
      expect(data["status"]).to eq("locked")

      mutate(staff, "unlock", access_id: access.id)
      expect(response).to have_http_status(:ok)
      expect(data["status"]).to eq("invited")
      audit = link_audits(access, "activation_unlocked").sole
      expect(audit.user_id).to eq(staff.id)
      expect(audit.metadata).to include("failed_attempts_cleared" => 5)

      mutate(staff, "revoke", access_id: access.id)
      expect(response).to have_http_status(:unprocessable_content)
      expect(access.reload).to be_invited
      mutate(staff, "revoke", access_id: access.id, reason: "Access ended at employee request")
      expect(response).to have_http_status(:ok)
      expect(data["status"]).to eq("revoked")
      audit = link_audits(access, "revoked").sole
      expect(audit.user_id).to eq(staff.id)
      expect(audit.metadata).to include("reason" => "Access ended at employee request")
    end

    it "shows an accepted sign-up result to the client without rotating the invite" do
      issued = invite!(employee, actor: staff, delivery: "code")
      post_activation(activation_params(employee, code: issued.code))
      expect_sign_up_started
      accept_clerk_invitation!("user_accepted_test")

      mutate(client, "resend", access_id: issued.link.id, delivery: "email")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "sign_up_accepted", "error" => EmployeeLinks::Resend::ACCEPTED)
      expect(issued.link.reload.invite_generation).to eq(1)
      expect(link_audits(issued.link, "invite_resent")).to be_empty
    end

    it "gives clients and staff different next steps for an accepted sign-up that can no longer finish" do
      issued = invite!(employee, actor: staff, delivery: "code")
      post_activation(activation_params(employee, code: issued.code))
      expect_sign_up_started
      accept_clerk_invitation!("user_stale_rollout")
      issued.link.update!(invite_expires_at: 1.minute.ago)

      mutate(client, "resend", access_id: issued.link.id, delivery: "email")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "sign_up_accepted",
        "error" => "This person already created their account, but that sign-up can no longer finish. Ask #{company.organization.name} to reset this sign-up.")

      mutate(staff, "resend", access_id: issued.link.id, delivery: "code")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "sign_up_accepted", "error" => EmployeeLinks::Resend::ACCEPTED_STALE)
      expect(issued.link.reload.invite_generation).to eq(1)
      expect(link_audits(issued.link, "invite_resent")).to be_empty
    end

    it "tells staff to reset an accepted sign-up that bind would refuse, not to have the person sign in" do
      issued = invite!(employee, actor: staff)
      post_activation(activation_params(employee, token: issued.token))
      expect_sign_up_started
      accept_clerk_invitation!("user_mismatch_rollout")
      # The bind rule (Bind.link_bindable?) now refuses this sign-up's address.
      employee.update_columns(email: "worker.new@example.test")

      mutate(staff, "resend", access_id: issued.link.id, delivery: "email")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "sign_up_accepted", "error" => EmployeeLinks::Resend::ACCEPTED_STALE)
      expect(issued.link.reload.invite_generation).to eq(1)
    end

    it "shows a failed staff reset as pending and audits a successful retry with a fresh code" do
      issued = invite!(employee, actor: staff, delivery: "code")
      post_activation(activation_params(employee, code: issued.code))
      expect_sign_up_started

      mutate(staff, "reset_sign_up", access_id: issued.link.id, delivery: "code")
      expect(response).to have_http_status(:unprocessable_content)
      expect(link_audits(issued.link, "sign_up_reset_started")).to be_empty

      allow(clerk).to receive(:revoke_invitation).and_return(success: false, status: 503)
      mutate(staff, "reset_sign_up", access_id: issued.link.id, delivery: "code", reason: "Unfinished sign-up")
      expect(response).to have_http_status(:unprocessable_content)
      get_panel(staff)
      expect(data["reset_pending"]).to be true
      expect(issued.link.reload.invite_code_digest).to be_nil

      get rollout_path(staff), headers: headers(staff)
      expect(data.dig("todo", "reset_pending")).to eq([ { "id" => employee.id, "name" => employee.display_name } ])
      expect(data.dig("todo", "expiring")).to be_empty
      get rollout_path(client), headers: headers(client)
      expect(data.dig("todo", "reset_pending")).to be_empty

      allow(clerk).to receive(:revoke_invitation).and_return(success: true)
      mutate(staff, "reset_sign_up", access_id: issued.link.id, delivery: "code", reason: "Unfinished sign-up")
      expect(response).to have_http_status(:ok)
      expect(data["reset_pending"]).to be false
      next_code = response.parsed_body.dig("print", "code")
      expect(next_code).not_to eq(issued.code)
      expect(issued.link.reload.invite_code_digest).to eq(EmployeeAccountLink.code_digest(next_code))

      %w[sign_up_reset_started sign_up_reset_resumed sign_up_reset].each do |action|
        audit = link_audits(issued.link, action).sole
        expect(audit.user_id).to eq(staff.id)
        expect(audit.metadata["reason"]).to eq("Unfinished sign-up")
      end

      get rollout_path(staff), headers: headers(staff)
      expect(data.dig("todo", "reset_pending")).to be_empty
    end

    it "keeps expired, unswept invitations in the to-do list alongside upcoming expirations" do
      expired = invite!(employee, actor: staff, delivery: "code").link
      expired.update!(invite_expires_at: 1.minute.ago)
      expiring = create(:employee, company: company)
      invite!(expiring, actor: staff, delivery: "code").link.update!(invite_expires_at: 2.days.from_now)
      invite!(create(:employee, company: company), actor: staff, delivery: "code")

      get rollout_path(client), headers: headers(client)
      expect(response).to have_http_status(:ok)
      expect(data.dig("todo", "expiring")).to contain_exactly(
        include("id" => employee.id, "expired" => true), include("id" => expiring.id, "expired" => false)
      )
      expect(expired.reload).to be_invited
    end

    it "keeps client-submitted new hires awaiting approval out of termination cleanup" do
      cleanup = create(:employee, company: company, status: "inactive")
      create(:employee, company: company, status: "inactive", portal_pending_approval: true, pay_rate: 0)

      get rollout_path(staff), headers: headers(staff)
      expect(response).to have_http_status(:ok)
      expect(data.dig("todo", "cleanup").pluck("id")).to eq([ cleanup.id ])
    end

    it "requires employees sharing their payroll login email to be invited by email from their record" do
      client.update!(email: employee.email, name: employee.display_name)
      ready = create(:employee, company: company, email: "another.worker@example.test", phone: "671-555-0103")

      [ staff, client ].each do |actor|
        get rollout_path(actor), headers: headers(actor)
        expect(response).to have_http_status(:ok)
        expect(data.dig("counts", "ready_to_invite")).to eq(1)
        expect(data["candidates"]).to contain_exactly(
          include("id" => employee.id, "email_ready" => false, "email_review_required" => true),
          include("id" => ready.id, "email_ready" => true, "email_review_required" => false)
        )
      end

      email_wave(client, [ employee.id ])
      expect(response).to have_http_status(:ok)
      expect(data["results"].sole).to include("id" => employee.id, "outcome" => "error", "message" => include('Confirm "this is me"'))
      expect(employee.employee_account_links).to be_empty

      mutate(client, "invite", delivery: "email", confirm_same_person_email: true)
      expect(response).to have_http_status(:ok)
      expect(employee.employee_account_links.sole.claim_user).to eq(client)
    end

    # The count uses the invite's own rule (InviteEligibility.blocker), so no
    # one is counted ready whom the invite would then refuse.
    it "lists people an invite would refuse as needs info, with the reason, and leaves them out of ready" do
      employee
      no_birth = create(:employee, company: company, first_name: "Avery", email: "avery@example.test", phone: "671-555-0104")
      no_birth.update_columns(date_of_birth: nil)
      no_ssn = create(:employee, :contractor, company: company, first_name: "Casey", email: "casey@example.test",
        date_of_birth: Date.new(1990, 3, 4))
      no_ssn.update_columns(ssn_encrypted: nil)
      no_ein = create(:employee, :business_contractor, company: company, first_name: "Robin", email: "books@example.test")
      no_ein.update_columns(contractor_ein: nil)
      business = create(:employee, :business_contractor, company: company, first_name: "Jordan", email: "jordan@example.test")
      # Turned off and missing a date of birth: shown as Turned off, so not
      # counted under Needs info either.
      turned_off = create(:employee, company: company, first_name: "Riley", email: "riley@example.test", phone: "671-555-0105")
      turned_off.update_columns(date_of_birth: nil)
      EmployeeAccountLink.create!(company: company, employee: turned_off, status: "revoked", revoked_at: 1.day.ago,
        revoked_reason: "Left the restaurant")

      [ staff, client ].each do |actor|
        get rollout_path(actor), headers: headers(actor)
        expect(response).to have_http_status(:ok)
        expect(data.dig("counts", "ready_to_invite")).to eq(2)
        expect(data.dig("counts", "needs_info")).to eq(3)
        expect(data["candidates"].pluck("id")).to contain_exactly(employee.id, business.id)

        people = data["people"].index_by { |row| row["id"] }
        expect(people.fetch(no_birth.id)).to include("state" => "needs_info", "can_invite" => false, "needs_attention" => true,
          "needs_info_reason" => "Add a date of birth before inviting this employee to the employee app.")
        expect(people.fetch(no_ssn.id)).to include("state" => "needs_info",
          "needs_info_reason" => "Add a 9-digit SSN before inviting this contractor to the employee app.")
        expect(people.fetch(no_ein.id)).to include("state" => "needs_info",
          "needs_info_reason" => EmployeeLinks::InviteEligibility::BUSINESS_EIN_MESSAGE)
        expect(people.fetch(business.id)).to include("state" => "not_invited", "can_invite" => true, "needs_info_reason" => nil)
        expect(people.fetch(employee.id)).to include("state" => "not_invited", "can_invite" => true)
        expect(people.fetch(turned_off.id)).to include("state" => "turned_off", "needs_info_reason" => nil)
        expect(data["people"].count { |row| row["state"] == "needs_info" }).to eq(data.dig("counts", "needs_info"))
      end

      # The invite says the same thing.
      expect { invite!(no_birth, actor: staff) }.to raise_error(EmployeeLinks::Error,
        "Add a date of birth before inviting this employee to the employee app.")
    end

    it "counts current access, shows cleanup and pending work, and uses the existing lock alert" do
      locked = invite!(employee, actor: staff, delivery: "code").link
      locked.update!(failed_activation_attempts: 5, activation_locked_at: Time.current, activation_locked_until: 23.hours.from_now)
      as_staff_in(company) do
        AuditLog.record!(organization_id: company.organization_id, company_id: company.id, actor: EmployeeLinks.verifier_actor,
          record_type: "companies", record_id: company.id, action: "employee_links#activation_lock_alert")
      end
      expiring = create(:employee, company: company, email: nil)
      invite!(expiring, actor: staff, delivery: "code").link.update!(invite_expires_at: 2.days.from_now)
      cleanup = create(:employee, company: company, status: "inactive")
      ready = create(:employee, company: company, email: "ready@example.test", phone: "671-555-0102")
      former = create(:employee, company: company, status: "terminated", termination_date: Date.new(2026, 10, 1))
      active = create(:employee, company: company, email: "active@example.test", phone: "671-555-0103")
      ends = 1.year.from_now
      EmployeeAccountLink.create!(company: company, employee: former, user: client, status: "former", former_access_until: ends)
      EmployeeAccountLink.create!(company: company, employee: active, user: client, status: "active")

      get rollout_path(client), headers: headers(client)
      expect(response).to have_http_status(:ok)
      expect(data["counts"]).to eq("ready_to_invite" => 1, "needs_info" => 0, "invited" => 1, "active" => 1,
        "needs_contact_details" => 1, "locked" => 1, "former" => 1)
      expect(data["candidates"].pluck("id")).to eq([ ready.id ])
      expect(data.dig("todo", "locked").pluck("id")).to eq([ employee.id ])
      expect(data.dig("todo", "expiring").pluck("id")).to eq([ expiring.id ])
      expect(data.dig("todo", "needs_contact_details").pluck("id")).to eq([ expiring.id ])
      expect(data.dig("todo", "cleanup").pluck("id")).to eq([ cleanup.id ])
      expect(data["lock_alert"]).to be_present

      get "/api/v1/client/employees/#{former.id}/employee_app", headers: headers(client)
      expect(response).to have_http_status(:ok)
      expect(data).to include("status" => "former")
      expect(Time.iso8601(data["former_access_until"])).to be_within(1.second).of(ends)
    end
  end
end
