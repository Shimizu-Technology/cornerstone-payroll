# frozen_string_literal: true

require "rails_helper"

# Phone sign-up and sign-in for employees with no email
# (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md): a staff-printed code, DOB and SSN-4,
# then a phone instead of an email; Payroll makes a phone-only Clerk user and
# /auth/me binds it after a text-code sign-in. Real token verification and the
# RLS guard in raise mode, as in the lifecycle spec; only Clerk's Backend API
# is a double.
RSpec.describe "Employee app phone sign-in", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  PHONE = "+16715550123"

  let(:company) { create(:company, name: "Example Diner") }
  let(:staff) { create(:user, role: :admin, company: company) }
  let(:employee) do
    create(:employee, company: company, first_name: "Riley", last_name: "Santos", email: nil,
      date_of_birth: Date.new(1990, 4, 12))
  end
  let(:clerk_phone_users) { [] }

  before do
    enable_employee_app!(company)
    # Phone sign-in runs only while two-step sign-in is required.
    allow(MfaPolicy).to receive(:enabled?).and_return(true)
    # Clerk offers a text code only as the second step (ClerkPhoneSignInGuard).
    allow(ClerkPhoneSignInGuard).to receive(:safe?).and_return(true)
    allow(clerk).to receive(:create_phone_user) do |phone_number:, password:, public_metadata:|
      clerk_phone_users << { phone_number: phone_number, password: password, public_metadata: public_metadata }
      { success: true, user_id: "user_phone_#{clerk_phone_users.length}", phone_number_id: "idn_#{clerk_phone_users.length}" }
    end
    allow(clerk).to receive(:reserve_phone_for_second_factor).and_return(success: true)
    allow(clerk).to receive(:update_user_password).and_return(success: true)
    allow(clerk).to receive(:users_with_phone_number).and_return([])
    allow(clerk).to receive(:lookup_user).and_return(missing: true)
    # A renewed nonce lands in the Clerk user's metadata, as Clerk merges it.
    allow(clerk).to receive(:update_public_metadata) do |subject, metadata|
      created = clerk_phone_users[subject.delete_prefix("user_phone_").to_i - 1]
      created[:public_metadata] = created[:public_metadata].merge(metadata) if created
      { success: true }
    end
  end

  def allow_phone_sign_in!(company, allowed: true)
    profile = company.client_operating_profiles.order(:effective_on).last
    profile.update_columns(options: profile.options.deep_merge("employee_portal" => { "phone_sign_in" => allowed }))
  end

  def printed_code!(employee)
    invite!(employee, actor: staff, delivery: "code")
  end

  PASSWORD = "Fictional-Pass-2026"

  def phone_activation(employee, code: nil, token: nil, phone: "671-555-0123", password: PASSWORD)
    post_activation(activation_params(employee, code: code, token: token, phone: phone, password: password, email: nil).compact)
  end

  # A session that finished its second step (the text code, after the password).
  def phone_session(subject = "user_phone_1", **claims)
    bearer(subject, fva: [ 0, 0 ], two_factor_enabled: true, **claims)
  end

  # What Clerk reports for the phone-only user Payroll made: the phone, a
  # password, and the phone reserved as the text-code second step.
  def phone_clerk_user!(subject = "user_phone_#{clerk_phone_users.length}", index: -1, phone: PHONE, **overrides)
    created = clerk_phone_users.fetch(index)
    data = {
      "id" => subject, "public_metadata" => created.fetch(:public_metadata).deep_stringify_keys,
      "email_addresses" => [], "external_accounts" => [], "web3_wallets" => [], "password_enabled" => true,
      "totp_enabled" => false, "created_at" => 1.minute.ago.to_i * 1000,
      "phone_numbers" => [ { "phone_number" => phone, "reserved_for_second_factor" => true,
                             "verification" => { "status" => "verified", "strategy" => "admin" } } ]
    }.merge(overrides)
    allow(clerk).to receive(:fetch_user).with(subject).and_return(data)
    data
  end

  def expect_sign_in_phone
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to eq("next" => "sign_in_phone", "sign_up_url" => nil, "message" => nil)
  end

  describe "sign-up" do
    before { allow_phone_sign_in!(company) }

    it "signs up with a staff-printed code and a phone, binds after a text-code sign-in, and records no email" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)

      expect_sign_in_phone
      pending = invite.link.reload.user
      expect(pending).to have_attributes(role: "portal_employee", email: nil, sign_in_phone_e164: PHONE,
        pending_clerk_user_id: "user_phone_1", invitation_status: "pending", clerk_id: nil, active: true)
      expect(pending).to be_phone_sign_in
      expect(clerk_phone_users.sole).to include(phone_number: PHONE, password: PASSWORD)
      expect(clerk).to have_received(:reserve_phone_for_second_factor).with("idn_1")
      expect(clerk_phone_users.sole.fetch(:public_metadata)).to include(payroll_user_id: pending.id, payroll_sign_in: "phone",
        payroll_employee_link_id: invite.link.id, payroll_invite_generation: invite.link.invite_generation)
      expect(clerk).not_to have_received(:create_invitation)
      expect(link_audits(invite.link, "sign_up_started").sole.metadata).to include("sign_in" => "phone", "phone_last4" => "0123")

      phone_clerk_user!("user_phone_1")
      get "/api/v1/auth/me", headers: phone_session

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("roles", "employee_links_count")).to eq(1)
      expect(pending.reload).to have_attributes(clerk_id: "user_phone_1", invitation_status: "accepted",
        pending_clerk_user_id: nil, invite_nonce_digest: nil, email: nil)
      expect(pending.sign_in_phone_verified_at).to be_present
      expect(invite.link.reload).to be_active
      expect(employee.reload.email).to be_nil
      expect(link_audits(invite.link, "activated").sole.metadata).to include("sign_in" => "phone")
      bound = AuditLog.where(action: "authentication#clerk_identity_bound", record_id: pending.id).sole
      expect(bound.metadata).to include("source" => "phone_sign_up", "clerk_id" => "user_phone_1")

      get "/api/v1/employee/links", headers: phone_session
      expect(response.parsed_body.fetch("links").sole).to include("id" => invite.link.id, "status" => "active")
    end

    it "binds nothing and activates no link under Sign in as; the worker's own text-code sign-in still does" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)
      expect_sign_in_phone
      pending = invite.link.reload.user
      phone_clerk_user!("user_phone_1")
      keys = %w[clerk_id invitation_status pending_clerk_user_id invite_nonce_digest sign_in_phone_verified_at active]
      before_user = pending.attributes.slice(*keys)
      before_link = invite.link.reload.attributes
      audits = AuditLog.count

      get "/api/v1/auth/me", headers: phone_session(act: { "sub" => "user_support" })

      expect(response).to have_http_status(:unauthorized)
      expect(response.body).to be_empty
      expect(pending.reload.attributes.slice(*keys)).to eq(before_user)
      expect(invite.link.reload.attributes).to eq(before_link)
      expect(AuditLog.count).to eq(audits)
      expect(clerk).not_to have_received(:fetch_user)

      get "/api/v1/auth/me", headers: phone_session
      expect(response).to have_http_status(:ok)
      expect(pending.reload).to have_attributes(clerk_id: "user_phone_1", invitation_status: "accepted")
      expect(invite.link.reload).to be_active
    end

    it "asks for a password before any check, and passes on Clerk's reason when it refuses one" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code, password: nil)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "password_required")
      expect(invite.link.reload.failed_activation_attempts).to eq(0)

      allow(clerk).to receive(:create_phone_user)
        .and_return(success: false, password_rejected: true, error: "Password has been found in an online data breach.")
      phone_activation(employee, code: invite.code, password: "password1")
      expect(response.parsed_body).to eq("error" => "Password has been found in an online data breach.", "code" => "password_rejected")
      expect(invite.link.reload.user.pending_clerk_user_id).to be_nil
    end

    it "never keeps a Clerk user whose phone couldn't be made the text-code step" do
      allow(clerk).to receive(:reserve_phone_for_second_factor).and_return(success: false)
      invite = printed_code!(employee)

      phone_activation(employee, code: invite.code)

      expect(response).to have_http_status(:service_unavailable)
      expect(clerk).to have_received(:delete_user).with("user_phone_1", email: nil)
      expect(invite.link.reload.user.pending_clerk_user_id).to be_nil
    end

    it "keeps the Clerk user on a retry with the same phone, and replaces it for a different phone" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)
      expect_sign_in_phone
      allow(clerk).to receive(:lookup_user).with("user_phone_1").and_return(user: { "id" => "user_phone_1" })
      phone_activation(employee, code: invite.code, phone: "(671) 555-0123", password: "Another-Fictional-2026")
      expect_sign_in_phone
      expect(clerk_phone_users.size).to eq(1)
      expect(clerk).to have_received(:update_user_password).with("user_phone_1", "Another-Fictional-2026")

      phone_activation(employee, code: invite.code, phone: "671 555 0199")

      expect_sign_in_phone
      expect(clerk).to have_received(:delete_user).with("user_phone_1", email: nil)
      expect(invite.link.reload.user).to have_attributes(sign_in_phone_e164: "+16715550199", pending_clerk_user_id: "user_phone_2")

      # The replaced Clerk user can't bind, even with its old metadata.
      phone_clerk_user!("user_phone_1", index: 0)
      get "/api/v1/auth/me", headers: phone_session("user_phone_1")
      expect(response).to have_http_status(:unauthorized)
      expect(invite.link.reload).to be_invited
    end

    it "renews the window but never changes the password of a sign-up someone already signed in with" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)
      allow(clerk).to receive(:lookup_user).with("user_phone_1")
        .and_return(user: { "id" => "user_phone_1", "last_sign_in_at" => 1.minute.ago.to_i * 1000 })

      phone_activation(employee, code: invite.code, password: "Attacker-Chosen-2026")

      expect_sign_in_phone
      expect(clerk).not_to have_received(:update_user_password)
      expect(clerk).to have_received(:update_public_metadata).with("user_phone_1", hash_including(:payroll_invite_nonce))
    end

    it "never replaces a phone sign-up someone already signed in with; it finishes by signing in or a staff reset" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)
      allow(clerk).to receive(:lookup_user).with("user_phone_1")
        .and_return(user: { "id" => "user_phone_1", "last_sign_in_at" => 1.minute.ago.to_i * 1000 })

      phone_activation(employee, code: invite.code, phone: "671 555 0199")

      expect(response.parsed_body).to include("next" => "sign_in")
      expect(clerk).not_to have_received(:delete_user)
      expect(invite.link.reload.user).to have_attributes(sign_in_phone_e164: PHONE, pending_clerk_user_id: "user_phone_1")
    end

    it "makes a new Clerk user when the earlier one is gone from Clerk" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)
      allow(clerk).to receive(:lookup_user).with("user_phone_1").and_return(missing: true)

      phone_activation(employee, code: invite.code)

      expect_sign_in_phone
      expect(clerk).not_to have_received(:delete_user)
      expect(invite.link.reload.user.pending_clerk_user_id).to eq("user_phone_2")
    end

    it "is off while two-step sign-in isn't required, so a text code is never the whole sign-in" do
      allow(MfaPolicy).to receive(:enabled?).and_return(false)
      invite = printed_code!(employee)

      phone_activation(employee, code: invite.code)

      expect(response.parsed_body).to include("code" => "phone_sign_in_off")
      expect(clerk).not_to have_received(:create_phone_user)
      expect(TenantSubdomainRegistry.send(:phone_sign_in_for, company)).to be(false)
    end

    it "refuses, after the check passed, while Clerk would take a text code as the first step" do
      allow(ClerkPhoneSignInGuard).to receive(:safe?).and_return(false)
      invite = printed_code!(employee)

      phone_activation(employee, code: invite.code)

      expect(response.parsed_body).to include("code" => "phone_sign_in_off")
      expect(clerk).not_to have_received(:create_phone_user)
    end

    it "refuses when the company hasn't turned phone sign-in on, after the check passed" do
      allow_phone_sign_in!(company, allowed: false)
      invite = printed_code!(employee)

      phone_activation(employee, code: invite.code)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq("error" => EmployeeLinks::PHONE_SIGN_IN_OFF, "code" => "phone_sign_in_off")
      expect(clerk).not_to have_received(:create_phone_user)
      expect(invite.link.reload).to have_attributes(user_id: nil, failed_activation_attempts: 0)
      expect(link_audits(invite.link, "sign_up_phone_refused").sole.metadata).to include("reason" => "phone_sign_in_off")
    end

    it "refuses an emailed invite and a code a client printed: only a staff-printed code starts a phone sign-up" do
      employee.update!(email: "riley.own@example.net")
      emailed = invite!(employee, actor: staff)

      phone_activation(employee, token: emailed.token)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq("error" => EmployeeLinks::PHONE_CODE_ONLY, "code" => "phone_code_only")

      other = create(:employee, company: company, first_name: "Alex", last_name: "Cruz", email: nil, date_of_birth: Date.new(1988, 1, 2))
      client_code = printed_code!(other)
      client_code.link.update_columns(invite_code_issued_by_staff: false)
      phone_activation(other, code: client_code.code)
      expect(response.parsed_body).to include("code" => "phone_code_only")
      expect(clerk).not_to have_received(:create_phone_user)
    end

    it "answers sign_in for a phone another login already holds, without making a Clerk user" do
      other_company_employee = create(:employee, company: company, first_name: "Alex", last_name: "Cruz", email: nil,
        date_of_birth: Date.new(1988, 1, 2))
      create(:user, role: :portal_employee, company: company, email: nil, sign_in_phone_e164: PHONE, name: other_company_employee.display_name)
      invite = printed_code!(employee)

      phone_activation(employee, code: invite.code)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("next" => "sign_in", "sign_up_url" => nil)
      expect(clerk).not_to have_received(:create_phone_user)
    end

    it "refuses a number from a region that isn't on before any check, naming the allowed places" do
      invite = printed_code!(employee)

      [ "+44 20 7946 0958", "555-0123", "671-055-0123", "416 555 0123", "670 555 0123" ].each do |phone|
        phone_activation(employee, code: invite.code, phone: phone)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to include("code" => "phone_number_unsupported",
          "regions" => [ "Guam", "United States" ])
      end
      expect(clerk).not_to have_received(:create_phone_user)
      expect(invite.link.reload.failed_activation_attempts).to eq(0)
    end

    it "accepts a Northern Mariana Islands number once that region is on" do
      allow(PhoneSignInRegions).to receive(:enabled).and_return(%w[GU MP US])
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code, phone: "670 555 0123")

      expect_sign_in_phone
      expect(clerk_phone_users.sole).to include(phone_number: "+16705550123")
    end

    it "removes a never-bound Clerk user Payroll made for that phone earlier, then tries once more" do
      orphan = { "id" => "user_orphan", "email_addresses" => [], "created_at" => 1.day.ago.to_i * 1000,
                 "public_metadata" => { "payroll_sign_in" => "phone", "payroll_user_id" => 999 } }
      calls = 0
      allow(clerk).to receive(:create_phone_user) do |phone_number:, password:, public_metadata:|
        calls += 1
        next { success: false, conflict: :phone_taken, status_code: 422 } if calls == 1

        clerk_phone_users << { phone_number: phone_number, password: password, public_metadata: public_metadata }
        { success: true, user_id: "user_phone_1", phone_number_id: "idn_1" }
      end
      allow(clerk).to receive(:users_with_phone_number).with(PHONE).and_return([ orphan ])
      invite = printed_code!(employee)

      phone_activation(employee, code: invite.code)

      expect_sign_in_phone
      expect(clerk).to have_received(:delete_user).with("user_orphan", email: nil)
    end

    it "never removes a phone sign-up's Clerk user made in the last few minutes, which another sign-up may be saving" do
      allow(clerk).to receive(:create_phone_user).and_return(success: false, conflict: :phone_taken, status_code: 422)
      allow(clerk).to receive(:users_with_phone_number).with(PHONE).and_return(
        [ { "id" => "user_new", "email_addresses" => [], "created_at" => 1.minute.ago.to_i * 1000,
            "public_metadata" => { "payroll_sign_in" => "phone" } } ]
      )
      invite = printed_code!(employee)

      phone_activation(employee, code: invite.code)

      expect(response.parsed_body).to include("next" => "sign_in")
      expect(clerk).not_to have_received(:delete_user)
    end

    it "never removes a Clerk user that holds the phone for anyone else" do
      allow(clerk).to receive(:create_phone_user).and_return(success: false, conflict: :phone_taken, status_code: 422)
      allow(clerk).to receive(:users_with_phone_number).with(PHONE).and_return(
        [ { "id" => "user_staff", "email_addresses" => [ { "email_address" => "staff@example.net" } ], "public_metadata" => {} } ]
      )
      invite = printed_code!(employee)

      phone_activation(employee, code: invite.code)

      expect(response.parsed_body).to include("next" => "sign_in")
      expect(clerk).not_to have_received(:delete_user)
    end
  end

  describe "the rest of a phone sign-up's life" do
    before { allow_phone_sign_in!(company) }

    it "binds only within an hour of the last passing check; the same phone again opens a new hour" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)
      allow(clerk).to receive(:lookup_user).with("user_phone_1")
        .and_return(user: { "id" => "user_phone_1", "last_sign_in_at" => 1.minute.ago.to_i * 1000 })

      travel 61.minutes do
        phone_clerk_user!("user_phone_1")
        get "/api/v1/auth/me", headers: phone_session
        expect(response).to have_http_status(:unauthorized)
        expect(invite.link.reload).to be_invited

        # Holding the phone isn't enough; passing the check again is.
        phone_activation(employee, code: invite.code)
        expect_sign_in_phone
        expect(clerk).to have_received(:update_public_metadata).with("user_phone_1", hash_including(:payroll_invite_nonce))
        expect(clerk_phone_users.size).to eq(1)

        phone_clerk_user!("user_phone_1")
        get "/api/v1/auth/me", headers: phone_session
        expect(response).to have_http_status(:ok)
        expect(invite.link.reload).to be_active
      end
    end

    it "frees a number held by someone else's phone sign-up that closed before anyone signed in" do
      other = create(:employee, company: company, first_name: "Alex", last_name: "Cruz", email: nil, date_of_birth: Date.new(1988, 1, 2))
      abandoned = printed_code!(other)
      phone_activation(other, code: abandoned.code)
      squatter = abandoned.link.reload.user
      as_staff_in(company) { EmployeeLinks::Revoke.call(link: abandoned.link.reload, actor: staff, reason: "Wrong number") }

      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)

      expect_sign_in_phone
      expect(squatter.reload).to have_attributes(sign_in_phone_e164: nil, active: false, clerk_id: nil)
      expect(invite.link.reload.user).to have_attributes(sign_in_phone_e164: PHONE)
      expect(invite.link.user_id).not_to eq(squatter.id)
    end

    it "keeps requiring the second step for a bound phone login even if REQUIRE_MFA is turned off" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)
      phone_clerk_user!("user_phone_1")
      get "/api/v1/auth/me", headers: phone_session
      expect(invite.link.reload).to be_active

      allow(MfaPolicy).to receive(:enabled?).and_return(false)
      get "/api/v1/employee/links", headers: bearer("user_phone_1", sid: "sess_text_only")
      expect(response).to have_http_status(:forbidden)
      expect(MfaPolicy.step_up_level(user: invite.link.user)).to eq("second_factor")
      # A live-update ticket too: refused without the second step, issued with it.
      expect do
        CableTicketService.issue!(user: invite.link.user, company_id: company.id, clerk_token_payload: { "sub" => "user_phone_1", "fva" => [ 0, -1 ] })
      end.to raise_error(MfaPolicy::VerificationRequired)
      ticket = CableTicketService.issue!(user: invite.link.user, company_id: company.id,
        clerk_token_payload: { "sub" => "user_phone_1", "sid" => "sess_cable", "fva" => [ 0, 0 ], "two_factor_enabled" => true,
                               "iat" => Time.current.to_i, "exp" => 5.minutes.from_now.to_i })
      expect(ticket).to be_present
      expect(MfaPolicy.recently_step_up_verified?({ "fva" => [ 0, -1 ], "iat" => Time.current.to_i }, user: invite.link.user)).to be(false)
    end

    it "never offers phone sign-up for a demo company or in staging" do
      demo = company.dup.tap { |copy| copy.demo = true }
      expect(EmployeeLinks.phone_sign_in_allowed?(demo)).to be(false)

      invite = printed_code!(employee)
      allow(StagingOutboundPolicy).to receive(:staging?).and_return(true)
      phone_activation(employee, code: invite.code)
      expect(response).to have_http_status(:service_unavailable)
      expect(clerk).not_to have_received(:create_phone_user)
    end

    it "deletes an unused phone sign-up's Clerk user on a resend, so the new invite starts clean" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)
      allow(clerk).to receive(:lookup_user).with("user_phone_1").and_return(user: { "id" => "user_phone_1" })

      resent = as_staff_in(company) { EmployeeLinks::Resend.call(link: invite.link.reload, actor: staff, delivery: "code") }

      expect(clerk).to have_received(:delete_user).with("user_phone_1", email: nil)
      expect(invite.link.reload.user).to have_attributes(pending_clerk_user_id: nil, invite_nonce_digest: nil)
      phone_activation(employee, code: resent.code)
      expect_sign_in_phone
      expect(invite.link.reload.user.pending_clerk_user_id).to eq("user_phone_2")
    end

    it "keeps a phone sign-up someone already signed in with on a resend, and tells staff" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)
      allow(clerk).to receive(:lookup_user).with("user_phone_1")
        .and_return(user: { "id" => "user_phone_1", "last_sign_in_at" => 1.minute.ago.to_i * 1000 })

      expect do
        as_staff_in(company) { EmployeeLinks::Resend.call(link: invite.link.reload, actor: staff, delivery: "code") }
      end.to raise_error(EmployeeLinks::SignUpAccepted)
      expect(clerk).not_to have_received(:delete_user)
      expect(invite.link.reload.user.pending_clerk_user_id).to eq("user_phone_1")
    end

    it "reopens the same person's closed, unfinished phone sign-up for a new invite, and only with its new Clerk user" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)
      pending = invite.link.reload.user
      as_staff_in(company) { EmployeeLinks::Revoke.call(link: invite.link.reload, actor: staff, reason: "Started over") }
      expect(pending.reload).to have_attributes(active: false, deactivation_reason: "pending_sign_up_closed", pending_clerk_user_id: nil)

      fresh = printed_code!(employee)
      allow(clerk).to receive(:create_phone_user).and_return(success: false, status_code: 503)
      phone_activation(employee, code: fresh.code)
      expect(response).to have_http_status(:service_unavailable)
      expect(pending.reload).to have_attributes(active: false)
      expect(fresh.link.reload.user_id).to be_nil

      allow(clerk).to receive(:create_phone_user).and_return(success: true, user_id: "user_phone_9")
      employee.update_columns(first_name: "Rylee")
      phone_activation(employee, code: fresh.code)
      expect_sign_in_phone
      expect(pending.reload).to have_attributes(active: true, pending_clerk_user_id: "user_phone_9", name: employee.reload.display_name)
      expect(fresh.link.reload.user_id).to eq(pending.id)
    end

    it "never reopens a phone sign-up an admin deactivated" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)
      pending = invite.link.reload.user
      as_staff_in(company) { EmployeeLinks::Revoke.call(link: invite.link.reload, actor: staff, reason: "Started over") }
      pending.update_columns(deactivation_reason: "deactivated")

      fresh = printed_code!(employee)
      phone_activation(employee, code: fresh.code)

      expect(response.parsed_body).to include("next" => "sign_in")
      expect(pending.reload).not_to be_active
    end
  end

  describe "replacing a phone login after a number change" do
    before do
      allow_phone_sign_in!(company)
      allow(clerk).to receive(:revoke_user_sessions).and_return(success: true, revoked: 1)
    end

    let!(:invite) { printed_code!(employee) }
    let(:login) { invite.link.reload.user }

    before do
      phone_activation(employee, code: invite.code)
      phone_clerk_user!("user_phone_1")
      get "/api/v1/auth/me", headers: phone_session
      expect(invite.link.reload).to be_active
    end

    let(:org_admin) { create(:user, role: :org_admin, company: company, clerk_id: "user_org_admin") }

    def replace!(actor: org_admin, **options)
      as_staff_in(company) do
        EmployeeLinks::ReplacePhoneLogin.call(link: invite.link.reload, actor: actor, reason: "New number",
          identity_check_method: "in_person", **options)
      end
    end

    def replace_request(as: org_admin, headers: nil, namespace: "admin")
      post "/api/v1/#{namespace}/employees/#{employee.id}/employee_app/replace_phone_login",
        params: { access_id: invite.link.id, reason: "New number", identity_check_method: "in_person" }.to_json,
        headers: (headers || bearer(as.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true))
          .merge("CONTENT_TYPE" => "application/json", "X-Company-Id" => company.id.to_s)
    end

    it "needs an organization admin, an in-person check and a reason" do
      expect { replace!(actor: staff) }.to raise_error(EmployeeLinks::Forbidden, /organization admins/)
      expect { replace!(identity_check_method: "phone_call_on_file") }.to raise_error(EmployeeLinks::Error, /in person/)
      expect { replace!(reason: " ") }.to raise_error(EmployeeLinks::Error, /reason/)
      expect(clerk).not_to have_received(:delete_user)
      expect(invite.link.reload).to be_active
    end

    it "closes the old login in Payroll first, frees its number, removes it from Clerk, and prints a fresh code" do
      allow(clerk).to receive(:revoke_user_sessions) do
        # Payroll already closed it by the time Clerk is asked.
        expect(login.reload).to have_attributes(active: false, clerk_id: nil)
        { success: true, revoked: 1 }
      end

      result = replace!

      expect(clerk).to have_received(:revoke_user_sessions).with("user_phone_1")
      expect(clerk).to have_received(:delete_user).with("user_phone_1", email: nil)
      expect(invite.link.reload).to be_revoked
      expect(login.reload).to have_attributes(active: false, deactivation_reason: "phone_login_replaced", clerk_id: nil,
        sign_in_phone_e164: nil, email: nil)
      expect(AuditLog.where(action: "authentication#employee_login_deactivated", record_id: login.id)).to be_empty
      expect(result.code).to be_present
      expect(result.path).to eq("sign_up")
      expect(result.link.claim_user_id).to be_nil
      expect(AuditLog.where(action: "authentication#phone_login_replaced", record_id: login.id).sole.metadata)
        .to include("clerk_id" => "user_phone_1", "identity_check_method" => "in_person", "phone_last4" => "0123")

      get "/api/v1/employee/links", headers: phone_session
      expect(response).not_to have_http_status(:ok)

      phone_activation(employee, code: result.code, phone: "671 555 0199")
      expect_sign_in_phone
      expect(result.link.reload.user).to have_attributes(sign_in_phone_e164: "+16715550199", active: true)
      expect(result.link.user_id).not_to eq(login.id)
    end

    it "keeps the replacement when Clerk can't remove the old Clerk user, which then opens nothing" do
      allow(clerk).to receive(:delete_user).and_return(success: false)

      result = replace!

      expect(result.code).to be_present
      expect(invite.link.reload).to be_revoked
      expect(login.reload).to have_attributes(active: false, clerk_id: nil, sign_in_phone_e164: nil)
      get "/api/v1/employee/links", headers: phone_session
      expect(response).not_to have_http_status(:ok)
    end

    it "changes nothing when a new invite couldn't be issued" do
      allow(EmployeeLinks::AppUrl).to receive(:origin_for).and_return(nil)

      expect { replace! }.to raise_error(EmployeeLinks::Error, EmployeeLinks::ReplacePhoneLogin::NO_ADDRESS)
      expect(invite.link.reload).to be_active
      expect(login.reload).to have_attributes(active: true, clerk_id: "user_phone_1", sign_in_phone_e164: PHONE)
      expect(clerk).not_to have_received(:delete_user)
    end

    it "refuses a phone login that also opens another employer, even one this company can't see" do
      other_company = create(:company, organization: company.organization, name: "Second Diner")
      other_employee = create(:employee, company: other_company, first_name: "Riley", last_name: "Santos", email: nil,
        date_of_birth: Date.new(1990, 4, 12))
      EmployeeAccountLink.create!(company: other_company, employee: other_employee, user: login, status: "active",
        activated_at: Time.current, invite_generation: 1)

      expect { replace! }.to raise_error(EmployeeLinks::Error, EmployeeLinks::ReplacePhoneLogin::OTHER_ACCESS)
      expect(clerk).not_to have_received(:delete_user)
      expect(login.reload).to be_active
    end

    it "fails closed when the cross-company check can't answer, and refuses an invite here routed to this login" do
      allow(EmployeeAccountLink).to receive(:login_has_eligible_link?).and_return(nil)
      expect { replace! }.to raise_error(EmployeeLinks::Error, EmployeeLinks::ReplacePhoneLogin::OTHER_ACCESS)

      allow(EmployeeAccountLink).to receive(:login_has_eligible_link?).and_call_original
      other = create(:employee, company: company, first_name: "Alex", last_name: "Cruz", email: nil, date_of_birth: Date.new(1988, 1, 2))
      routed = printed_code!(other)
      routed.link.update_columns(claim_user_id: login.id)
      expect { replace! }.to raise_error(EmployeeLinks::Error, EmployeeLinks::ReplacePhoneLogin::OTHER_ACCESS)
      expect(login.reload).to be_active
    end

    it "changes nothing when the new code's address isn't live, and nothing when the invite itself refuses" do
      allow(EmployeeLinks::AppUrl).to receive(:require_live_address!).and_raise(EmployeeLinks::Error, EmployeeLinks::AppUrl::NOT_LIVE)
      expect { replace! }.to raise_error(EmployeeLinks::Error, EmployeeLinks::AppUrl::NOT_LIVE)
      expect(login.reload).to have_attributes(active: true, clerk_id: "user_phone_1")

      allow(EmployeeLinks::AppUrl).to receive(:require_live_address!).and_call_original
      allow(EmployeeLinks::InviteEligibility).to receive(:check!).and_raise(EmployeeLinks::Error, "Add a hire date first.")
      expect { replace! }.to raise_error(EmployeeLinks::Error, "Add a hire date first.")
      expect(invite.link.reload).to be_active
      expect(login.reload).to have_attributes(active: true, clerk_id: "user_phone_1", sign_in_phone_e164: PHONE)
      expect(clerk).not_to have_received(:delete_user)
    end

    it "refuses staff who may not reset two-step sign-in before asking them to step up" do
      staff.update_columns(clerk_id: "user_plain_admin")
      replace_request(as: staff, headers: bearer("user_plain_admin", fva: [ 30, 30 ], two_factor_enabled: true))

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq("error" => "Only organization admins can replace a phone login")
    end

    it "leaves the staff status empty for a login with neither an email nor a sign-in phone" do
      replace!
      expect(EmployeeAppRollout.new(company).send(:sign_in_method_of, login.reload)).to be_nil
    end

    it "is an admin panel action that needs the admin's own fresh second factor, and never a client's" do
      replace_request(headers: bearer("user_org_admin", fva: [ 30, 30 ], two_factor_enabled: true))
      expect(response).to have_http_status(:forbidden)
      expect(invite.link.reload).to be_active

      client = create(:user, role: :client, company: company, clerk_id: "user_client_manager")
      CompanyAssignment.create!(user: client, company: company) if defined?(CompanyAssignment)
      replace_request(as: client, namespace: "client")
      expect(response).not_to have_http_status(:ok)
      expect(invite.link.reload).to be_active

      replace_request
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("print", "code")).to be_present
      expect(invite.link.reload).to be_revoked
    end
  end

  describe "binding" do
    before { allow_phone_sign_in!(company) }

    let!(:invite) { printed_code!(employee) }

    before do
      phone_activation(employee, code: invite.code)
      expect_sign_in_phone
    end

    {
      "an email address" => { "email_addresses" => [ { "email_address" => "someone@example.net" } ] },
      "no password" => { "password_enabled" => false },
      "a social login" => { "external_accounts" => [ { "provider" => "oauth_google" } ] },
      "a different sign-in phone" => { "phone_numbers" => [ { "phone_number" => "+16715550999", "verification" => { "status" => "verified" } } ] },
      "an unverified phone" => { "phone_numbers" => [ { "phone_number" => PHONE, "verification" => { "status" => "unverified" } } ] }
    }.each do |label, overrides|
      it "never binds a Clerk user with #{label}" do
        phone_clerk_user!("user_phone_1", **overrides)
        get "/api/v1/auth/me", headers: phone_session

        expect(response).to have_http_status(:unauthorized)
        expect(invite.link.reload).to be_invited
        expect(User.where(clerk_id: "user_phone_1")).to be_empty
      end
    end

    it "never binds a Clerk user other than the one Payroll made, even carrying its metadata" do
      created = clerk_phone_users.sole
      allow(clerk).to receive(:fetch_user).with("user_attacker").and_return(
        "id" => "user_attacker", "public_metadata" => created.fetch(:public_metadata).deep_stringify_keys,
        "email_addresses" => [], "phone_numbers" => [ { "phone_number" => PHONE, "verification" => { "status" => "verified" } } ]
      )
      get "/api/v1/auth/me", headers: phone_session("user_attacker")

      expect(response).to have_http_status(:unauthorized)
      expect(invite.link.reload).to be_invited
    end

    it "never binds once the company turns phone sign-in off" do
      allow_phone_sign_in!(company, allowed: false)
      phone_clerk_user!("user_phone_1")
      get "/api/v1/auth/me", headers: phone_session

      expect(response.parsed_body).to include("mfa_required" => true, "mfa_verified" => false)
      expect(response.parsed_body).not_to have_key("user")
      expect(invite.link.reload).to be_invited
    end

    it "stops a bound phone login while the company has phone sign-in off, and lets it back in after" do
      phone_clerk_user!("user_phone_1")
      get "/api/v1/auth/me", headers: phone_session
      expect(invite.link.reload).to be_active

      allow_phone_sign_in!(company, allowed: false)
      get "/api/v1/employee/links", headers: phone_session
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "mfa_required")

      allow_phone_sign_in!(company)
      get "/api/v1/employee/links", headers: phone_session
      expect(response).to have_http_status(:ok)
    end

    context "with two-step sign-in required" do
      def second_step_headers = phone_session

      it "binds with the password and a text code to the sign-in phone, its usual second step" do
        phone_clerk_user!("user_phone_1")
        get "/api/v1/auth/me", headers: second_step_headers

        expect(response).to have_http_status(:ok)
        expect(invite.link.reload).to be_active
      end

      it "never binds or opens anything while Clerk would take a text code as the first step" do
        allow(ClerkPhoneSignInGuard).to receive(:safe?).and_return(false)
        phone_clerk_user!("user_phone_1")
        get "/api/v1/auth/me", headers: second_step_headers

        expect(response.parsed_body["mfa_required"]).to be(true)
        expect(invite.link.reload).to be_invited
      end

      it "refuses a session without a second step, then binds; an authenticator app counts as the second step too" do
        phone_clerk_user!("user_phone_1", "totp_enabled" => true)
        get "/api/v1/auth/me", headers: bearer("user_phone_1")
        expect(response.parsed_body).to include("mfa_required" => true)
        expect(invite.link.reload).to be_invited

        get "/api/v1/auth/me", headers: second_step_headers
        expect(response).to have_http_status(:ok)
        expect(invite.link.reload).to be_active

        get "/api/v1/employee/links", headers: second_step_headers
        expect(response).to have_http_status(:ok)
      end

      it "refuses a bound phone login's requests once it has no password or no second step, and when Clerk can't answer" do
        phone_clerk_user!("user_phone_1")
        get "/api/v1/auth/me", headers: second_step_headers
        expect(invite.link.reload).to be_active

        phone_clerk_user!("user_phone_1", "password_enabled" => false)
        get "/api/v1/employee/links", headers: bearer("user_phone_1", fva: [ 0, 0 ], two_factor_enabled: true, sid: "sess_new")
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).to include("code" => "mfa_enrollment_required")

        phone_clerk_user!("user_phone_1", "phone_numbers" => [ { "phone_number" => PHONE, "reserved_for_second_factor" => false,
                                                                "verification" => { "status" => "verified" } } ])
        get "/api/v1/employee/links", headers: bearer("user_phone_1", fva: [ 0, 0 ], two_factor_enabled: true, sid: "sess_newer")
        expect(response).to have_http_status(:forbidden)

        phone_clerk_user!("user_phone_1", "email_addresses" => [ { "email_address" => "added.later@example.net" } ])
        get "/api/v1/employee/links", headers: bearer("user_phone_1", fva: [ 0, 0 ], two_factor_enabled: true, sid: "sess_email")
        expect(response).to have_http_status(:forbidden)

        allow(clerk).to receive(:fetch_user).with("user_phone_1").and_return(nil)
        get "/api/v1/employee/links", headers: bearer("user_phone_1", fva: [ 0, 0 ], two_factor_enabled: true, sid: "sess_other")
        expect(response).to have_http_status(:forbidden)
      end
    end
  end

  describe "switching between email and phone" do
    before { allow_phone_sign_in!(company) }

    it "sends an email sign-up on a link with an open phone sign-up to sign in, until staff reset it" do
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)
      expect_sign_in_phone

      post_activation(activation_params(employee, code: invite.code, email: "riley.new@example.net"))
      expect(response.parsed_body).to include("next" => "sign_in")
      expect(clerk).not_to have_received(:create_invitation)

      allow(clerk).to receive(:lookup_user).with("user_phone_1").and_return(
        user: { "id" => "user_phone_1", "public_metadata" => clerk_phone_users.sole.fetch(:public_metadata).deep_stringify_keys }
      )
      reset = as_staff_in(company) do
        EmployeeLinks::ResetSignUp.call(link: invite.link.reload, actor: staff, reason: "Wants to use email", delivery: "code")
      end
      expect(clerk).to have_received(:delete_user).with("user_phone_1", email: nil)
      expect(invite.link.reload.user).to have_attributes(pending_clerk_user_id: nil, sign_in_phone_e164: PHONE)

      post_activation(activation_params(employee, code: reset.code, email: "riley.new@example.net"))
      expect_sign_up_started
      expect(invite.link.reload.user).to have_attributes(email: "riley.new@example.net", sign_in_phone_e164: nil)
    end

    it "moves a pending email sign-up to the phone once Clerk confirms its invitation is closed" do
      invite = printed_code!(employee)
      post_activation(activation_params(employee, code: invite.code, email: "riley.new@example.net"))
      expect_sign_up_started

      phone_activation(employee, code: invite.code)

      expect_sign_in_phone
      expect(clerk).to have_received(:revoke_invitation).with("inv_1")
      expect(invite.link.reload.user).to have_attributes(email: nil, sign_in_phone_e164: PHONE, clerk_invitation_id: nil)
    end
  end

  describe "signing in: the number and password, before any session" do
    let(:cache) { ActiveSupport::Cache::MemoryStore.new }
    let(:no_such_user) { EmployeeLinks::PhoneSignIn::NO_SUCH_USER }

    before do
      allow_phone_sign_in!(company)
      allow(Rails).to receive(:cache).and_return(cache)
      allow(clerk).to receive(:verify_password) { |subject, password| subject == "user_phone_1" && password == PASSWORD ? :verified : :wrong }
      allow(clerk).to receive(:create_sign_in_ticket).with("user_phone_1").and_return("one-use-ticket")
    end

    # A phone sign-up whose Clerk account is as Payroll made it. bound: the
    # person has signed in once and the link is active.
    def phone_login!(bound: true)
      invite = printed_code!(employee)
      phone_activation(employee, code: invite.code)
      account = phone_clerk_user!("user_phone_1")
      allow(clerk).to receive(:lookup_user).with("user_phone_1").and_return(user: account)
      get "/api/v1/auth/me", headers: phone_session if bound
      invite.link.reload
    end

    def phone_sign_in(phone: "671-555-0123", password: PASSWORD, device: nil, ip: "203.0.113.5", headers: {}, query: "")
      post "/api/v1/employee/phone_sign_in#{query}", params: { phone: phone, password: password, device_token: device }.compact.to_json,
        headers: { "CONTENT_TYPE" => "application/json", "Origin" => EmployeeLinkHelpers::APP_URL, "REMOTE_ADDR" => ip }.merge(headers).compact
    end

    def expect_failed
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq("error" => Api::V1::EmployeePortal::PhoneSignInsController::FAILED, "code" => "phone_sign_in_failed")
    end

    it "answers a ticket for the right number and password, at sign-up's last step and afterwards" do
      [ false, true ].each do |bound|
        bound ? get("/api/v1/auth/me", headers: phone_session) : phone_login!(bound: false)
        phone_sign_in
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to eq("ticket" => "one-use-ticket")
        expect(response.headers["Cache-Control"]).to include("no-store")
      end
    end

    it "gives one answer, after the same Clerk check, for a wrong password, an unknown number, and a login that may not sign in" do
      link = phone_login!
      phone_sign_in(password: "Wrong-Pass-2026")
      expect_failed
      expect(clerk).to have_received(:verify_password).with("user_phone_1", "Wrong-Pass-2026")

      phone_sign_in(phone: "671 555 0177")
      expect_failed
      expect(clerk).to have_received(:verify_password).with(no_such_user, PASSWORD).once

      allow_phone_sign_in!(company, allowed: false)
      phone_sign_in
      expect_failed
      allow_phone_sign_in!(company)

      company.update_columns(active: false)
      phone_sign_in
      expect_failed
      company.update_columns(active: true)

      link.user.update_columns(active: false)
      phone_sign_in
      expect_failed
      expect(clerk).to have_received(:verify_password).with(no_such_user, PASSWORD).exactly(4).times
      expect(clerk).not_to have_received(:create_sign_in_ticket)
    end

    it "never gives a ticket for an account Clerk wouldn't ask a text code of, or has locked or banned" do
      phone_login!
      open_phone = [ { "phone_number" => PHONE, "reserved_for_second_factor" => false, "verification" => { "status" => "verified" } } ]
      [ { "phone_numbers" => open_phone }, { "phone_numbers" => open_phone, "totp_enabled" => true }, { "email_addresses" => [ { "email_address" => "added.later@example.net" } ] },
        { "username" => "someone" }, { "locked" => true }, { "banned" => true } ].each do |change|
        allow(clerk).to receive(:lookup_user).with("user_phone_1").and_return(user: phone_clerk_user!("user_phone_1", **change))
        phone_sign_in
        expect_failed
      end
      expect(clerk).not_to have_received(:create_sign_in_ticket)
    end

    it "stops a number after ten tries from one network, known or not, without asking Clerk again, and a right password doesn't start the count over" do
      phone_login!
      10.times { phone_sign_in(ip: "198.51.100.7") }
      expect(response).to have_http_status(:ok)
      phone_sign_in(ip: "198.51.100.7")
      expect(response).to have_http_status(:too_many_requests)

      [ PHONE, "+16715550177" ].each do |phone|
        10.times { phone_sign_in(phone: phone, password: "Wrong-Pass-2026") }
        expect_failed
        phone_sign_in(phone: phone)
        expect(response).to have_http_status(:too_many_requests)
        expect(response.parsed_body).to include("code" => "phone_sign_in_limited")
        expect(response.headers["Retry-After"].to_i).to be_between(1, 3600)
      end
      expect(clerk).to have_received(:verify_password).exactly(30).times
    end

    it "refuses when tries can't be counted, Clerk can't answer, or Clerk's settings aren't right" do
      phone_login!
      allow(clerk).to receive(:verify_password).and_return(nil)
      phone_sign_in
      expect(response).to have_http_status(:service_unavailable)

      allow(clerk).to receive(:verify_password).and_return(:verified)
      allow(cache).to receive(:increment).and_return(nil)
      phone_sign_in
      expect(response).to have_http_status(:service_unavailable)

      allow(cache).to receive(:increment).and_call_original
      allow(ClerkPhoneSignInGuard).to receive(:safe?).and_return(false)
      phone_sign_in
      expect(response).to have_http_status(:service_unavailable)
      expect(clerk).not_to have_received(:create_sign_in_ticket)
    end

    it "never lets someone else's guesses stop the phone the employee normally signs in on" do
      phone_login!
      # The password alone gives no mark; a signed-in session, past the text code, does.
      phone_sign_in
      expect(response.parsed_body).not_to have_key("device_token")
      get "/api/v1/employee/links", headers: phone_session
      device = response.parsed_body.fetch("phone_device_token")

      # Six networks use up every guess this number has.
      6.times { |network| 10.times { phone_sign_in(password: "Wrong-Pass-2026", ip: "198.51.100.#{network}") } }
      phone_sign_in(ip: "198.51.100.200")
      expect(response).to have_http_status(:too_many_requests)

      phone_sign_in(device: device, ip: "198.51.100.0")
      expect(response).to have_http_status(:ok)

      # The mark is no password, has its own ten tries, and is only this number's.
      9.times { phone_sign_in(device: device, password: "Wrong-Pass-2026") }
      expect_failed
      phone_sign_in(device: device)
      expect(response).to have_http_status(:too_many_requests)
      marks = EmployeeLinks::PhoneSignInDevice
      expect(marks.id_for(PHONE, device)).to be_present
      expect(marks.id_for("+16715550177", device)).to be_nil
      expect(marks.id_for(PHONE, "forged")).to be_nil
    end

    it "gives no device mark to a session that hasn't finished the text code" do
      phone_login!
      get "/api/v1/employee/links", headers: bearer("user_phone_1", fva: [ 0, -1 ], two_factor_enabled: true)
      expect(response).not_to have_http_status(:ok)
      expect(response.body).not_to include("phone_device_token")
    end

    it "stops a signed-in phone login and new ones as soon as staff save the setting off from today, and lets them back in" do
      link = phone_login!
      today = PayrollBusinessClock.today
      first = company.client_operating_profiles.order(:effective_on).last
      first.update_columns(effective_on: today - 60, ends_on: today + 13)
      scheduled = ClientOperatingProfile.create!(first.attributes.except("id", "created_at", "updated_at")
        .merge("effective_on" => today + 14, "ends_on" => nil, "version" => first.version + 1, "reason" => "Scheduled change"))
      staff.update!(role: :org_admin, clerk_id: "user_staff")
      allow(PhoneSignInReadiness).to receive(:check).and_return(PhoneSignInReadiness::Result.new(problem: nil))
      save = lambda do |on|
        patch "/api/v1/admin/companies/#{company.id}/operating_profile",
          params: { effective_on: today.iso8601, reason: "Phone sign-in", changes: { "employee_portal.phone_sign_in" => on },
                    lock_version: company.client_operating_profiles.history_order.first.lock_version }.to_json,
          headers: bearer("user_staff", fva: [ 0, 0 ], two_factor_enabled: true).merge("CONTENT_TYPE" => "application/json")
        expect(response).to have_http_status(:ok), response.body
      end
      # The session's second step is remembered before the change.
      get "/api/v1/employee/links", headers: phone_session
      expect(response).to have_http_status(:ok)

      save.call(false)
      expect(scheduled.reload.option_value("employee_portal.phone_sign_in")).to be(false)
      get "/api/v1/employee/links", headers: phone_session
      expect(response).to have_http_status(:forbidden)
      phone_sign_in
      expect_failed
      expect(EmployeeLinks.openable?(link.user.reload, link.reload, azp: EmployeeLinkHelpers::APP_URL)).to be(false)
      travel(15.days) { expect(EmployeeLinks.phone_sign_in_on_for?(link.user)).to be(false) }

      save.call(true)
      expect(PhoneSignInReadiness).to have_received(:check).once
      get "/api/v1/employee/links", headers: phone_session
      expect(response).to have_http_status(:ok)
      phone_sign_in
      expect(response.parsed_body).to eq("ticket" => "one-use-ticket")
    end

    it "lets a rehired person sign in to their closed login only while an invite to it is open, and reactivates it" do
      link = phone_login!
      user = link.user
      as_staff_in(company) { EmployeeLinks::Close.revoke!(link, reason: "Left the job", actor: staff) }
      expect(user.reload).to have_attributes(active: false, deactivation_reason: "last_employee_link_closed")
      phone_sign_in
      expect_failed

      invite = printed_code!(employee.reload)
      expect(invite).to have_attributes(path: "reactivate")
      expect(invite.link.claim_user_id).to eq(user.id)
      invite.link.update_columns(invite_expires_at: 1.minute.ago)
      phone_sign_in
      expect_failed
      invite.link.update_columns(invite_expires_at: 1.day.from_now)
      invite.link.update_columns(invite_code_issued_by_staff: false)
      phone_sign_in
      expect_failed
      invite.link.update_columns(invite_code_issued_by_staff: true)
      user.update_columns(deactivation_reason: "deactivated")
      phone_sign_in
      expect_failed
      user.update_columns(deactivation_reason: "last_employee_link_closed")

      phone_sign_in
      expect(response.parsed_body).to eq("ticket" => "one-use-ticket")
      # The session alone opens nothing until the invite check passes.
      clerk_session!("sess_rehired", user_id: "user_phone_1",
        created_at: user.deactivated_at + EmployeeLinks::SessionFence::SESSION_SKEW_ALLOWANCE + 1.second)
      get "/api/v1/employee/links", headers: phone_session(sid: "sess_rehired")
      expect(response).to have_http_status(:not_found)

      post "/api/v1/employee/links/reactivate", params: activation_params(employee, code: invite.code).to_json,
        headers: phone_session(sid: "sess_rehired").merge("CONTENT_TYPE" => "application/json")
      expect(response).to have_http_status(:created), response.body
      expect(user.reload).to be_active
      expect(invite.link.reload).to have_attributes(status: "active", user_id: user.id)
    end

    it "stops phone logins and gives no ticket once the company's employee app is off, whatever the phone setting still says" do
      phone_login!
      get "/api/v1/employee/links", headers: phone_session
      expect(response).to have_http_status(:ok)
      company.client_operating_profiles.sole.update_columns(employee_portal_enabled: false)
      get "/api/v1/employee/links", headers: phone_session
      expect(response).to have_http_status(:forbidden)
      phone_sign_in
      expect_failed
      expect(EmployeeLinks.phone_sign_in_allowed?(company)).to be(false)
      expect(clerk).not_to have_received(:create_sign_in_ticket)
    end

    it "closes one employer's link when that employer turns the setting off, even while another still has it on" do
      link = phone_login!
      user = link.user
      other = create(:company, organization: company.organization)
      email_login = build(:user, role: :portal_employee, company: other)
      expect(EmployeeLinks.phone_login_allowed_at?(user, company)).to be(true)
      expect(EmployeeLinks.phone_login_allowed_at?(user, other)).to be(false)
      expect(EmployeeLinks.phone_login_allowed_at?(email_login, other)).to be(true)

      azp = EmployeeLinkHelpers::APP_URL
      expect(EmployeeLinks.openable?(user, link, azp: azp)).to be(true)
      expect(EmployeeLinks::AppUrl.employee_companies_for_login(user)).to eq([ link.company ])
      allow_phone_sign_in!(company, allowed: false)
      expect(EmployeeLinks.openable?(user, link, azp: azp)).to be(false)
      expect(EmployeeLinks::AppUrl.employee_companies_for_login(user)).to be_empty
      expect(Timekeeping::TimeOnly.grantable?(user, link.company)).to be(false)
    end

    it "refuses staff, client and email logins, even with the right password for their Clerk account" do
      allow(clerk).to receive(:verify_password) { |subject, _password| subject == no_such_user ? :wrong : :verified }
      create(:user, role: :admin, company: company, clerk_id: "user_staff")
      create(:user, role: :client, company: company, clerk_id: "user_client")
      create(:user, role: :portal_employee, company: company, clerk_id: "user_email")
      # The employee record's own contact number isn't a sign-in number either.
      employee.update_columns(phone: PHONE)

      phone_sign_in
      expect_failed
      expect(clerk).to have_received(:verify_password).with(no_such_user, PASSWORD).once
      %i[admin client].each do |role|
        login = build(:user, role: role, company: company, email: nil, sign_in_phone_e164: PHONE)
        expect(login).not_to be_valid
      end
    end

    it "refuses other sites and requests that name no site, before any check" do
      phone_login!
      [ "https://evil.example", "https://employees.example.test.evil.example", "http://employees.example.test", "null", "", nil ].each do |origin|
        phone_sign_in(headers: { "Origin" => origin })
        expect(response).to have_http_status(:forbidden)
        expect(response.body).to be_blank
      end
      expect(clerk).not_to have_received(:verify_password)
    end

    it "keeps the password, the number and the ticket out of logs, audit rows, jobs and error reports" do
      phone_login!
      output = StringIO.new
      logger = ActiveSupport::Logger.new(output, level: Logger::DEBUG)
      original = Rails.logger
      audits = AuditLog.maximum(:id).to_i
      [ Rails, ActionController::Base, ActiveRecord::Base ].each { |owner| owner.logger = logger }
      ActiveJob::Base.queue_adapter.enqueued_jobs.clear if ActiveJob::Base.queue_adapter.respond_to?(:enqueued_jobs)

      phone_sign_in
      expect(response).to have_http_status(:ok)
      phone_sign_in(password: "Wrong-Secret-2026")
      allow(clerk).to receive(:verify_password).and_return(nil)
      phone_sign_in
      allow(cache).to receive(:increment).and_raise(Errno::ECONNREFUSED)
      phone_sign_in

      secrets = [ PASSWORD, "Wrong-Secret-2026", "one-use-ticket", "5550123", "555-0123" ]
      expect(output.string).to include("phone_sign_in")
      secrets.each { |secret| expect(output.string.lines.grep(/#{Regexp.escape(secret)}/)).to eq([]) }
      rows = AuditLog.where("id > ?", audits).map { |row| row.attributes.to_json }.join
      jobs = ActiveJob::Base.queue_adapter.try(:enqueued_jobs).to_a.to_json
      secrets.each { |secret| expect(rows + jobs).not_to include(secret) }

      service = EmployeeLinks::PhoneSignIn.new(phone: PHONE, password: PASSWORD, ip: "203.0.113.5")
      result = EmployeeLinks::PhoneSignIn::Result.new(outcome: :ticket, ticket: "one-use-ticket")
      expect("#{service.inspect} #{result.inspect} #{result}").not_to match(/#{PASSWORD}|one-use-ticket/)

      reported = CornerstoneSentry.scrub_value({ "phone" => PHONE, "password" => PASSWORD, "device_token" => "mark", "ticket" => "one-use-ticket" })
      expect(reported.values.uniq).to eq([ "[FILTERED]" ])
    ensure
      [ Rails, ActionController::Base, ActiveRecord::Base ].each { |owner| owner.logger = original } if original
    end

    it "offers a phone number on the shared address only while a live company has it on" do
      allow(RequestPathCache).to receive(:store).and_return(ActiveSupport::Cache::NullStore.new)
      ask = ->(origin) { get("/api/v1/employee/phone_sign_in", headers: { "Origin" => origin }.compact); response.parsed_body }
      available = -> { ask.call(EmployeeLinkHelpers::APP_URL) }
      expect(available.call).to eq("available" => true)
      expect([ "https://evil.example", nil ].map(&ask)).to all(eq("available" => false))

      company.update_columns(active: false)
      expect(available.call).to eq("available" => false)
      company.update_columns(active: true)
      allow_phone_sign_in!(company, allowed: false)
      expect(available.call).to eq("available" => false)
      allow_phone_sign_in!(company)
      allow(MfaPolicy).to receive(:enabled?).and_return(false)
      expect(available.call).to eq("available" => false)
    end

    it "takes the number and password only from the body, never with a Sign in as grant, and only as text" do
      phone_login!
      phone_sign_in(query: "?phone=%2B16715550123")
      expect(response).to have_http_status(:bad_request)
      phone_sign_in(headers: { ViewAsGrant::HEADER => "1" })
      expect(response).to have_http_status(:forbidden)
      [ { phone: [ PHONE ] }, { password: { "a" => "b" } }, { password: "x" * 257 }, { phone: "" } ].each do |bad|
        phone_sign_in(**bad)
        expect_failed
      end
      expect(clerk).not_to have_received(:verify_password)
    end

    it "holds every refusal to full steps of time, so how long Clerk took says little" do
      pauses = []
      allow(EmployeeLinks::ResponseFloor).to receive(:enabled?).and_return(true)
      allow(EmployeeLinks::ResponseFloor).to receive(:pause) { |seconds| pauses << seconds }
      step = Api::V1::EmployeePortal::PhoneSignInsController::REFUSAL_STEP
      { 0.4 => 1.1, 1.4 => 0.1, 1.6 => 1.4 }.each do |elapsed, wait|
        allow(EmployeeLinks::ResponseFloor).to receive(:now).and_return(100.0 + elapsed)
        EmployeeLinks::ResponseFloor.wait_since(100.0, step: step)
        expect(pauses.pop).to be_within(0.001).of(wait)
      end

      allow(EmployeeLinks::ResponseFloor).to receive(:now).and_call_original
      phone_sign_in(phone: "671 555 0177")
      expect(pauses.pop).to be_between(0, step)
      # A request with nothing to check says nothing about a number, so it holds no thread.
      phone_sign_in(phone: "")
      expect_failed
      expect(pauses).to be_empty
    end
  end

  it "shows staff that an active login signs in with a phone, by its last 4 digits only" do
    allow_phone_sign_in!(company)
    invite = printed_code!(employee)
    phone_activation(employee, code: invite.code)
    phone_clerk_user!("user_phone_1")
    get "/api/v1/auth/me", headers: phone_session

    row = as_staff_in(company) { EmployeeAppRollout.new(company).employee_status(employee, invite.link.reload) }
    expect(row).to include(sign_in_method: "phone", sign_in_phone_last4: "0123")
    expect(row.values.join(" ")).not_to include("5550123")
  end
end
