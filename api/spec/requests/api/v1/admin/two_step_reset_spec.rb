# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Resetting someone's two-step sign-in", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:organization) { company.organization }
  let(:org_admin) { create(:user, company: company, role: "org_admin", clerk_id: "user_org_admin") }
  let(:super_admin) { create(:user, company: company, role: "super_admin", clerk_id: "user_super_admin") }
  let(:target) { create(:user, company: company, role: "accountant", clerk_id: "user_target", email: "target@example.test") }
  let(:enrolled) do
    { "id" => "user_target", "two_factor_enabled" => true, "totp_enabled" => true, "backup_code_enabled" => true,
      "phone_numbers" => [ { "id" => "idn_phone", "reserved_for_second_factor" => true } ],
      "passkeys" => [ { "id" => "pk_one" }, { "id" => "pk_two" } ] }
  end
  let(:cleared) do
    enrolled.merge("two_factor_enabled" => false, "totp_enabled" => false, "backup_code_enabled" => false,
      "phone_numbers" => [ { "id" => "idn_phone", "reserved_for_second_factor" => false } ], "passkeys" => [])
  end
  let(:all_removed) { TwoStepSignInReset::CATEGORIES.index_with { "removed" } }
  let(:confirmation) { { identity_verified: true, identity_check_method: "phone_call_on_file" } }
  let(:intent_action) { TwoStepSignInReset::INTENT_ACTION }
  let(:outcome_action) { TwoStepSignInReset::OUTCOME_ACTION }
  let(:live_sessions) { ClerkInvitationService::LIVE_SESSION_STATUSES }

  # Clerk's view of each person, changed by the reset's calls the way Clerk
  # changes it. @clerk_down makes every lookup fail.
  let(:accounts) { {} }

  def clerk_account(subject, account = enrolled)
    accounts[subject] = account.deep_dup.merge("id" => subject)
  end

  def second_factors_off(account, keep_backup_codes: false)
    account.merge!("two_factor_enabled" => false, "totp_enabled" => false)
    account["backup_code_enabled"] = false unless keep_backup_codes
    account["phone_numbers"].each { |phone| phone["reserved_for_second_factor"] = false }
  end

  before do
    clerk_account("user_target")
    allow(clerk).to receive(:lookup_user) do |subject|
      next if @clerk_down

      accounts[subject] ? { user: accounts[subject].deep_dup } : { missing: true }
    end
    allow(clerk).to receive(:disable_mfa) { |subject| second_factors_off(accounts[subject]) && true }
    allow(clerk).to receive(:delete_passkey) do |subject, id|
      accounts[subject]["passkeys"].reject! { |passkey| passkey["id"] == id }
      true
    end
    allow(clerk).to receive(:delete_backup_codes) do |subject|
      accounts[subject]["backup_code_enabled"] = false
      true
    end
    allow(clerk).to receive(:revoke_user_sessions).and_return(success: true, revoked: 2)
    # Clerk says each admin's own token session is still live.
    allow(clerk).to receive(:session_active_for?) { |sid, subject| sid == "sess_#{subject}" }
  end

  # A token whose second factor was verified just now.
  def stepped_up(actor, **claims)
    bearer(actor.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, **claims)
  end

  def reset(user = target, as: org_admin, headers: stepped_up(as), operation_id: SecureRandom.uuid, **params)
    post "/api/v1/admin/users/#{user.id}/reset_two_step", params: confirmation.merge(operation_id: operation_id, **params),
      headers: headers, as: :json
  end

  def events(action) = AuditLog.where(action: action).order(:id)

  # A Clerk double that fails the example if anything calls it.
  def forbid_clerk_calls!
    strict = instance_double(ClerkInvitationService)
    allow(ClerkInvitationService).to receive(:new).and_return(strict)
  end

  describe "who can reset whom" do
    it "lets an organization admin reset staff, client and employee app logins in their firm" do
      client = create(:user, company: company, role: "client", clerk_id: "user_client", email: "client@example.test")
      CompanyAssignment.create!(user: client, company: company)
      employee = create(:user, company: company, role: "portal_employee", clerk_id: "user_employee")
      manager = create(:user, company: company, role: "manager", clerk_id: "user_manager")

      [ target, client, employee, manager ].each do |user|
        clerk_account(user.clerk_id)
        reset(user)
        expect(response).to have_http_status(:ok), "#{user.role}: #{response.body}"
      end
    end

    it "lets a super admin reset another super admin, and anyone in another firm" do
      other_super = create(:user, company: company, role: "super_admin", clerk_id: "user_other_super")
      foreign = create(:user, company: create(:company), role: "org_admin", clerk_id: "user_foreign")
      [ other_super, foreign ].each do |user|
        clerk_account(user.clerk_id)
        reset(user, as: super_admin)
        expect(response).to have_http_status(:ok), response.body
      end
    end

    it "hides super admins and other firms' logins from an organization admin" do
      foreign = create(:user, company: create(:company), role: "accountant", clerk_id: "user_foreign")

      [ super_admin, foreign ].each do |user|
        reset(user)
        expect(response).to have_http_status(:not_found)
      end
      expect(clerk).not_to have_received(:disable_mfa)
    end

    it "refuses an admin's own two-step sign-in" do
      [ org_admin, super_admin ].each do |actor|
        reset(actor, as: actor)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).to include("code" => "self_reset", "nothing_changed" => true)
      end
      expect(clerk).not_to have_received(:lookup_user)
    end

    it "refuses roles below organization admin" do
      %w[admin manager accountant].each do |role|
        actor = create(:user, company: company, role: role, clerk_id: "user_actor_#{role}")
        reset(as: actor)
        expect(response).to have_http_status(:forbidden), role
      end
      expect(clerk).not_to have_received(:disable_mfa)
    end

    it "offers the action only where the admin may use it" do
      pending_login = create(:user, company: company, role: "manager", clerk_id: "pending_#{SecureRandom.uuid}",
        invitation_status: "pending")
      target
      get "/api/v1/admin/users", headers: stepped_up(org_admin)

      flags = response.parsed_body.fetch("data").to_h { |row| [ row.fetch("id"), row.fetch("can_reset_two_step") ] }
      expect(flags).to include(target.id => true, org_admin.id => false, pending_login.id => false)
      expect(flags).not_to have_key(super_admin.id)

      get "/api/v1/admin/users", headers: stepped_up(super_admin)
      flags = response.parsed_body.fetch("data").to_h { |row| [ row.fetch("id"), row.fetch("can_reset_two_step") ] }
      expect(flags).to include(org_admin.id => true, super_admin.id => false)

      manager = create(:user, company: company, role: "admin", clerk_id: "user_plain_admin")
      get "/api/v1/admin/users", headers: stepped_up(manager)
      expect(response.parsed_body.fetch("data").pluck("can_reset_two_step").uniq).to eq([ false ])
    end

    it "refuses in staging without calling Clerk" do
      previous = ENV.to_h.slice("DEPLOYMENT_ENV", "STAGING_TESTER_BINDINGS")
      ENV["DEPLOYMENT_ENV"] = "staging"
      admin = create(:user, company: company, role: "org_admin", clerk_id: "user_stagingadmin")
      tester = create(:user, company: company, role: "accountant", clerk_id: "user_stagingtester")
      ENV["STAGING_TESTER_BINDINGS"] = [ admin, tester ].map do |user|
        { user_id: user.id, email: user.email, clerk_subject: user.clerk_id }
      end.to_json
      expect(StagingOutboundPolicy.staging?).to be(true)
      forbid_clerk_calls!

      reset(tester, as: admin)
    ensure
      %w[DEPLOYMENT_ENV STAGING_TESTER_BINDINGS].each { |key| ENV[key] = previous&.fetch(key, nil) }

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "staging", "nothing_changed" => true)
      expect(AuditLog.where(action: [ intent_action, outcome_action ])).to be_empty
    end

    it "refuses during Payroll's Sign in as without calling Clerk" do
      target
      forbid_clerk_calls!

      reset(headers: stepped_up(org_admin).merge(ViewAsGrant::HEADER => "view-as-token"))

      expect(response).to have_http_status(:forbidden)
      expect(AuditLog.where(action: [ intent_action, outcome_action ])).to be_empty
      expect(target.reload).to have_attributes(clerk_id: "user_target", active: true)
    end
  end

  describe "the admin's own sign-in" do
    it "asks an enrolled admin for a fresh second factor, even while REQUIRE_MFA is off" do
      expect(MfaPolicy.enabled?).to be(false)
      [ [ 0, -1 ], [ 0, 10 ] ].each do |fva|
        reset(headers: bearer(org_admin.clerk_id, fva: fva, two_factor_enabled: true))
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")
      end
      expect(clerk).not_to have_received(:lookup_user)
    end

    it "sends an admin without two-step sign-in to set it up first" do
      reset(headers: bearer(org_admin.clerk_id, fva: [ 0, -1 ]))

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "mfa_enrollment_required")
      expect(clerk).not_to have_received(:lookup_user)
    end

    it "refuses a Clerk impersonation session" do
      reset(headers: stepped_up(org_admin, act: { sub: "user_support" }))

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "impersonated")
    end

    it "asks Clerk that the token's session is still live and the admin's own" do
      reset

      expect(response).to have_http_status(:ok)
      expect(clerk).to have_received(:session_active_for?).with("sess_user_org_admin", "user_org_admin")
    end

    it "refuses a token whose session was revoked or signed out, before touching the person" do
      allow(clerk).to receive(:session_active_for?).and_return(false)

      reset

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "admin_session_ended", "nothing_changed" => true)
      expect(clerk).not_to have_received(:lookup_user)
      expect(AuditLog.where(action: [ intent_action, outcome_action ])).to be_empty
    end

    it "fails closed when Clerk can't confirm the session" do
      allow(clerk).to receive(:session_active_for?).and_return(nil)

      reset

      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body).to include("code" => "admin_session_unverified", "nothing_changed" => true)
      expect(clerk).not_to have_received(:lookup_user)
    end
  end

  describe "the identity check" do
    it "requires the confirmation, a phone-or-in-person method and an operation id" do
      [
        { identity_verified: false },
        { identity_verified: "true" },
        { identity_check_method: "email" },
        { identity_check_method: nil }
      ].each do |params|
        reset(**params)
        expect(response).to have_http_status(:unprocessable_entity), params.inspect
        expect(response.parsed_body).to include("code" => "identity_check_required")
      end
      [ nil, "", "not-a-uuid" ].each do |operation_id|
        reset(operation_id: operation_id)
        expect(response.parsed_body).to include("code" => "operation_id_required")
      end
      expect(clerk).not_to have_received(:lookup_user)
      expect(AuditLog.where(action: [ intent_action, outcome_action ])).to be_empty
    end
  end

  describe "a reset" do
    it "removes every factor and passkey, signs out live and pending sessions, and records intent then outcome" do
      operation_id = SecureRandom.uuid
      allow(clerk).to receive(:disable_mfa) do |subject|
        expect(events(intent_action).count).to eq(1)
        expect(events(outcome_action)).to be_empty
        second_factors_off(accounts[subject]) && true
      end

      reset(identity_check_method: "in_person", operation_id: operation_id)

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("data")).to eq(
        "operation_id" => operation_id, "outcome" => "completed", "factors" => all_removed, "sessions" => "signed_out",
        "passkeys_removed" => 2, "sessions_revoked" => 2, "resumed" => false, "next_step" => nil
      )
      expect(clerk).to have_received(:disable_mfa).with("user_target").once
      expect(clerk).to have_received(:delete_passkey).with("user_target", "pk_one")
      expect(clerk).to have_received(:delete_passkey).with("user_target", "pk_two")
      expect(clerk).to have_received(:revoke_user_sessions).with("user_target", statuses: %w[active pending])
      expect(clerk).not_to have_received(:delete_backup_codes)

      intent, outcome = AuditLog.where(record_type: "users", record_id: target.id).order(:id).to_a
      expect(AuditLog.where(record_type: "users", record_id: target.id).count).to eq(2)
      [ intent, outcome ].each do |log|
        expect(log).to have_attributes(user_id: org_admin.id, organization_id: organization.id, company_id: nil,
          event_category: "security", subject_name: target.name)
        expect(log.metadata).to include("operation_id" => operation_id)
      end
      expect(intent.action).to eq(intent_action)
      expect(intent.metadata).to eq(
        "operation_id" => operation_id, "attempt" => 1, "resumed" => false, "actor_user_id" => org_admin.id,
        "target_user_id" => target.id, "target_organization_id" => organization.id, "target_role" => "accountant",
        "target_clerk_id" => "user_target", "identity_verified" => true, "identity_check_method" => "in_person",
        "actor_session_check" => "clerk_backend_api", "sign_out_requested" => true,
        "found" => { "text_code_phone_ids" => [ "idn_phone" ], "authenticator_app" => true, "backup_codes" => true,
                     "passkey_ids" => %w[pk_one pk_two] }
      )
      expect(outcome.action).to eq(outcome_action)
      expect(outcome.metadata).to include(
        "intent_id" => intent.id, "attempt" => 1, "outcome" => "completed", "factors" => all_removed,
        "sessions" => "signed_out", "sessions_revoked_count" => 2, "passkeys_removed" => 2, "sign_out_requested" => true
      )
    end

    it "files both events under the person's organization when a super admin resets another firm's login" do
      foreign = create(:user, company: create(:company), role: "accountant", clerk_id: "user_foreign")
      clerk_account("user_foreign")

      reset(foreign, as: super_admin)

      expect(response).to have_http_status(:ok)
      logs = AuditLog.where(record_type: "users", record_id: foreign.id)
      expect(logs.pluck(:action)).to contain_exactly(intent_action, outcome_action)
      expect(logs.pluck(:organization_id).uniq).to eq([ foreign.organization_id ])
      expect(foreign.organization_id).not_to eq(super_admin.organization_id)
    end

    it "keeps their sessions when the admin unticks sign out everywhere" do
      reset(sign_out: false)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "sessions")).to eq("kept")
      expect(clerk).not_to have_received(:revoke_user_sessions)
      expect(events(intent_action).last.metadata).to include("sign_out_requested" => false)
      expect(events(outcome_action).last.metadata).to include("sessions" => "kept")
    end

    it "removes backup codes Clerk left behind" do
      allow(clerk).to receive(:disable_mfa) { |subject| second_factors_off(accounts[subject], keep_backup_codes: true) && true }

      reset

      expect(response).to have_http_status(:ok)
      expect(clerk).to have_received(:delete_backup_codes).with("user_target")
    end

    it "reports each category from the final read-back: removed, still present or not set up" do
      clerk_account("user_target", enrolled.merge("backup_code_enabled" => false))
      # Clerk leaves the authenticator app and refuses one passkey.
      allow(clerk).to receive(:disable_mfa) do |subject|
        accounts[subject]["phone_numbers"].each { |phone| phone["reserved_for_second_factor"] = false }
        true
      end
      allow(clerk).to receive(:delete_passkey).with("user_target", "pk_two").and_return(false)
      allow(clerk).to receive(:revoke_user_sessions).and_return(success: false, error: "Could not list Clerk sessions")

      reset

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body).to include("code" => "two_step_reset_incomplete")
      expect(response.parsed_body.fetch("data")).to include(
        "outcome" => "incomplete", "passkeys_removed" => 1, "sessions" => "failed", "next_step" => "retry",
        "factors" => { "text_codes" => "removed", "authenticator_app" => "still_present", "backup_codes" => "not_set_up",
                       "passkeys" => "still_present" }
      )
      expect(events(outcome_action).last.metadata).to include("outcome" => "incomplete", "sessions" => "failed")
    end

    it "reports every category unverified when the read-back fails" do
      allow(clerk).to receive(:revoke_user_sessions) do
        @clerk_down = true
        { success: true, revoked: 2 }
      end

      reset

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body.dig("data", "factors")).to eq(TwoStepSignInReset::CATEGORIES.index_with { "unverified" })
    end

    it "signs them out even when there's nothing left to remove" do
      clerk_account("user_target", cleared)

      reset

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data")).to include(
        "outcome" => "completed", "sessions" => "signed_out",
        "factors" => TwoStepSignInReset::CATEGORIES.index_with { "not_set_up" }
      )
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).to have_received(:revoke_user_sessions).with("user_target", statuses: live_sessions)
    end
  end

  describe "the security record" do
    it "changes nothing when the intent can't be written" do
      allow(AuditLog).to receive(:record!).and_raise(ActiveRecord::StatementInvalid, "audit down")

      reset

      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body).to include("code" => "two_step_reset_not_recorded", "nothing_changed" => true)
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).not_to have_received(:delete_passkey)
      expect(clerk).not_to have_received(:revoke_user_sessions)
    end

    it "says the reset may have partly run when the outcome can't be written" do
      operation_id = SecureRandom.uuid
      allow(AuditLog).to receive(:record!).and_wrap_original do |original, **attributes|
        raise ActiveRecord::StatementInvalid, "audit down" if attributes[:action] == outcome_action

        original.call(**attributes)
      end

      reset(operation_id: operation_id)

      expect(response).to have_http_status(:internal_server_error)
      expect(response.parsed_body).to include("code" => "two_step_reset_unrecorded", "operation_id" => operation_id)
      expect(response.parsed_body["error"]).to include("may have partly run")
      expect(response.parsed_body).not_to have_key("nothing_changed")
      expect(events(intent_action).count).to eq(1)
    end
  end

  describe "retrying with the same operation id" do
    it "finishes the sign-out a partial reset left, without clearing anything again" do
      operation_id = SecureRandom.uuid
      allow(clerk).to receive(:revoke_user_sessions).and_return({ success: false, error: "Could not list Clerk sessions" },
        { success: true, revoked: 2 })

      reset(operation_id: operation_id)
      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body.fetch("data")).to include("factors" => all_removed, "sessions" => "failed", "next_step" => "retry")

      reset(operation_id: operation_id)

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("data")).to include(
        "operation_id" => operation_id, "outcome" => "completed", "factors" => all_removed, "sessions" => "signed_out",
        "resumed" => true, "passkeys_removed" => 0
      )
      expect(clerk).to have_received(:revoke_user_sessions).twice
      expect(clerk).to have_received(:disable_mfa).once
      expect(clerk).to have_received(:delete_passkey).twice
      expect(events(intent_action).pluck(Arel.sql("metadata -> 'attempt'"))).to eq([ 1, 2 ])
      expect(events(intent_action).last.metadata).to include("resumed" => true).and(satisfy { |metadata| !metadata.key?("found") })
      expect(events(outcome_action).pluck(Arel.sql("metadata ->> 'outcome'"))).to eq(%w[incomplete completed])
    end

    it "keeps the first attempt's sign-out choice" do
      operation_id = SecureRandom.uuid
      calls = 0
      allow(clerk).to receive(:disable_mfa) do |subject|
        # Clerk refuses the first time.
        (calls += 1) > 1 && second_factors_off(accounts[subject]) && true
      end

      reset(operation_id: operation_id, sign_out: false)
      expect(response).to have_http_status(:bad_gateway)
      reset(operation_id: operation_id, sign_out: true)

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "sessions")).to eq("kept")
      expect(clerk).not_to have_received(:revoke_user_sessions)
    end

    it "never clears a factor or passkey set up after the first attempt removed them" do
      operation_id = SecureRandom.uuid
      allow(clerk).to receive(:revoke_user_sessions).and_return({ success: false, error: "Could not list Clerk sessions" },
        { success: true, revoked: 1 })

      reset(operation_id: operation_id)
      accounts["user_target"].merge!("totp_enabled" => true, "two_factor_enabled" => true, "passkeys" => [ { "id" => "pk_new" } ])
      reset(operation_id: operation_id)

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("data")).to include(
        "outcome" => "completed", "sessions" => "signed_out",
        "factors" => { "text_codes" => "removed", "authenticator_app" => "set_up_again", "backup_codes" => "removed",
                       "passkeys" => "set_up_again" }
      )
      expect(clerk).to have_received(:disable_mfa).once
      expect(clerk).not_to have_received(:delete_passkey).with("user_target", "pk_new")
    end

    it "leaves text codes, the authenticator and backup codes alone when an earlier result wasn't recorded" do
      operation_id = SecureRandom.uuid
      outcome_writes = 0
      allow(AuditLog).to receive(:record!).and_wrap_original do |original, **attributes|
        if attributes[:action] == outcome_action && (outcome_writes += 1) == 1
          raise ActiveRecord::StatementInvalid, "audit down"
        end

        original.call(**attributes)
      end

      reset(operation_id: operation_id)
      expect(response).to have_http_status(:internal_server_error)
      # They set up an authenticator app again before the admin retries.
      accounts["user_target"].merge!("totp_enabled" => true, "two_factor_enabled" => true)
      reset(operation_id: operation_id)

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body.fetch("data")).to include("next_step" => "new_reset", "sessions" => "signed_out")
      expect(response.parsed_body.dig("data", "factors", "authenticator_app")).to eq("still_present")
      expect(clerk).to have_received(:disable_mfa).once
      expect(clerk).to have_received(:revoke_user_sessions).twice
    end

    it "treats an attempt that stopped with an error like one whose result wasn't recorded" do
      operation_id = SecureRandom.uuid
      allow(clerk).to receive(:revoke_user_sessions).and_raise(ActiveRecord::ConnectionNotEstablished, "database gone")

      reset(operation_id: operation_id)
      expect(response).to have_http_status(:internal_server_error)
      expect(events(outcome_action).last.metadata).to include("outcome" => "error")

      allow(clerk).to receive(:revoke_user_sessions).and_return(success: true, revoked: 1)
      accounts["user_target"]["phone_numbers"].first["reserved_for_second_factor"] = true
      reset(operation_id: operation_id)

      expect(response.parsed_body.dig("data", "factors", "text_codes")).to eq("still_present")
      expect(response.parsed_body.dig("data", "next_step")).to eq("new_reset")
      expect(clerk).to have_received(:disable_mfa).once
    end

    it "reports a phone turned back on for text codes as set up again, and leaves it" do
      operation_id = SecureRandom.uuid
      allow(clerk).to receive(:revoke_user_sessions).and_return({ success: false, error: "Could not list Clerk sessions" },
        { success: true, revoked: 1 })

      reset(operation_id: operation_id)
      accounts["user_target"]["phone_numbers"].first["reserved_for_second_factor"] = true
      reset(operation_id: operation_id)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "factors", "text_codes")).to eq("set_up_again")
      expect(clerk).to have_received(:disable_mfa).once
    end

    it "changes nothing more once the reset finished" do
      operation_id = SecureRandom.uuid

      reset(operation_id: operation_id)
      reset(operation_id: operation_id)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data")).to include("outcome" => "completed", "factors" => all_removed, "resumed" => true)
      expect(clerk).to have_received(:disable_mfa).once
      expect(clerk).to have_received(:revoke_user_sessions).once
    end

    it "refuses another admin's operation id, and one more than a day old" do
      other_admin = create(:user, company: company, role: "org_admin", clerk_id: "user_other_admin")
      operation_id = SecureRandom.uuid
      reset(operation_id: operation_id)

      reset(as: other_admin, operation_id: operation_id)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "operation_mismatch", "nothing_changed" => true)

      travel_to(25.hours.from_now) do
        reset(operation_id: operation_id, headers: stepped_up(org_admin))
      end
      expect(response.parsed_body).to include("code" => "operation_expired")
      expect(clerk).to have_received(:disable_mfa).once
    end
  end

  describe "rechecking right before the change" do
    it "stops when the admin lost the role after the request started" do
      allow(clerk).to receive(:lookup_user).with("user_target") do
        org_admin.update_columns(role: User.roles.fetch("manager"))
        { user: enrolled }
      end

      reset

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "changed", "nothing_changed" => true)
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).not_to have_received(:revoke_user_sessions)
      expect(events(outcome_action).last.metadata).to include("outcome" => "refused", "refusal" => "changed")
    end

    it "stops when the person's Clerk login or organization changed" do
      [
        -> { target.update_columns(clerk_id: "user_someone_else") },
        -> { target.update_columns(organization_id: create(:organization).id) },
        -> { org_admin.update_columns(active: false) }
      ].each do |change|
        allow(clerk).to receive(:lookup_user).with("user_target") do
          change.call
          { user: enrolled }
        end

        reset

        expect(response).to have_http_status(:conflict)
        target.update_columns(clerk_id: "user_target", organization_id: organization.id)
        org_admin.update_columns(active: true)
      end
      expect(clerk).not_to have_received(:disable_mfa)
    end
  end

  describe "one reset per person at a time" do
    it "refuses a second reset while another holds the person's lock" do
      target
      # A separate database session, like another request's.
      config = ActiveRecord::Base.connection_db_config.configuration_hash
      other = PG.connect({ dbname: config[:database], host: config[:host], port: config[:port], user: config[:username],
        password: config[:password] }.compact)
      key = [ TwoStepSignInReset::LOCK_NAMESPACE, target.id ]
      other.exec_params("SELECT pg_advisory_lock($1, $2)", key)

      reset

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "busy", "nothing_changed" => true)
      expect(clerk).not_to have_received(:lookup_user)
      expect(AuditLog.where(action: [ intent_action, outcome_action ])).to be_empty
    ensure
      other&.close
    end
  end

  describe "when there's nothing to reset" do
    it "refuses a login that hasn't been set up in Clerk without calling Clerk" do
      pending_login = create(:user, company: company, role: "manager", clerk_id: "pending_#{SecureRandom.uuid}",
        invitation_status: "pending")

      reset(pending_login)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "no_clerk_account")
      expect(clerk).not_to have_received(:lookup_user)
    end

    it "says so when Clerk has no such account" do
      accounts.clear

      reset

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "clerk_account_not_found")
    end

    it "changes nothing for someone with no two-step sign-in or passkey when they stay signed in" do
      clerk_account("user_target", cleared)

      reset(sign_out: false)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "nothing_enrolled", "nothing_changed" => true)
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).not_to have_received(:revoke_user_sessions)
      expect(AuditLog.where(action: [ intent_action, outcome_action ])).to be_empty
    end

    it "changes nothing when Clerk can't be reached" do
      @clerk_down = true

      reset

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body).to include("code" => "clerk_unavailable", "nothing_changed" => true)
      expect(clerk).not_to have_received(:disable_mfa)
      expect(AuditLog.where(action: [ intent_action, outcome_action ])).to be_empty
    end
  end
end
