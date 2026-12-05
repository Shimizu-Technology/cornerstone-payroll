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
  let(:sign_out_actions) { [ TwoStepSignInReset::SIGN_OUT_INTENT_ACTION, TwoStepSignInReset::SIGN_OUT_OUTCOME_ACTION ] }
  let(:ended_sessions) do
    [ { id: "sess_phone", status: "active", last_active_at: nil, result: "ended" },
      { id: "sess_task", status: "pending", last_active_at: nil, result: "ended" } ]
  end

  # Clerk's view of each person, changed by the reset's calls the way Clerk
  # changes it. @clerk_down makes every lookup fail, @on_lookup runs before
  # each lookup, and Clerk refuses to delete the passkeys in @kept_passkeys.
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
      @on_lookup&.call
      next if @clerk_down

      accounts[subject] ? { user: accounts[subject].deep_dup } : { missing: true }
    end
    allow(clerk).to receive(:disable_mfa) { |subject| second_factors_off(accounts[subject]) && true }
    allow(clerk).to receive(:delete_passkey) do |subject, id|
      next false if @kept_passkeys&.include?(id)

      accounts[subject]["passkeys"].reject! { |passkey| passkey["id"] == id }
      true
    end
    allow(clerk).to receive(:delete_backup_codes) do |subject|
      accounts[subject]["backup_code_enabled"] = false
      true
    end
    allow(clerk).to receive(:list_live_sessions)
      .and_return(sessions: ended_sessions.map { |session| session.except(:result) }, complete: true)
    allow(clerk).to receive(:end_live_sessions).and_return(listed: true, complete: true, sessions: ended_sessions)
    # Clerk says each admin's own token session is still live.
    allow(clerk).to receive(:session_active_for?) { |sid, subject| sid == "sess_#{subject}" }
  end

  # A token whose second factor was verified just now.
  def stepped_up(actor, **claims)
    bearer(actor.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, **claims)
  end

  # The setup_token of what Clerk shows for this person right now, as the
  # dialog gets it before the admin confirms.
  def shown(user = target)
    return "never-shown" unless accounts[user.clerk_id]

    TwoStepSignInReset.setup_token(user.clerk_id, TwoStepSignInReset.inventory(accounts[user.clerk_id]))
  end

  def reset(user = target, as: org_admin, headers: stepped_up(as), operation_id: SecureRandom.uuid, setup_token: shown(user), **params)
    post "/api/v1/admin/users/#{user.id}/reset_two_step",
      params: confirmation.merge(operation_id: operation_id, setup_token: setup_token, **params), headers: headers, as: :json
  end

  def sign_out_everywhere(user = target, as: org_admin, headers: stepped_up(as), operation_id: SecureRandom.uuid)
    post "/api/v1/admin/users/#{user.id}/sign_out_everywhere", params: { operation_id: operation_id }, headers: headers, as: :json
  end

  def current_setup(user = target, as: org_admin)
    get "/api/v1/admin/users/#{user.id}/two_step_setup", headers: stepped_up(as)
  end

  # Runs the block once, right after the intent is written (between the
  # first row lock and the one the Clerk changes run under).
  def after_intent(&block)
    allow(AuditLog).to receive(:record!).and_wrap_original do |original, **attributes|
      original.call(**attributes).tap { block.call if attributes[:action] == intent_action }
    end
  end

  def all_events = AuditLog.where(action: [ intent_action, outcome_action, *sign_out_actions ])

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
      expect(all_events).to be_empty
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

  describe "the live setup shown before acting" do
    it "reads each category and the open sessions from Clerk, and changes nothing" do
      current_setup

      expect(response).to have_http_status(:ok), response.body
      data = response.parsed_body.fetch("data")
      expect(data.fetch("factors")).to eq(
        "text_codes" => { "state" => "set_up", "count" => 1 }, "authenticator_app" => { "state" => "set_up" },
        "backup_codes" => { "state" => "set_up" }, "passkeys" => { "state" => "set_up", "count" => 2 }
      )
      expect(data.fetch("sessions")).to include("state" => "known")
      expect(data.dig("sessions", "items").pluck("id", "status")).to eq([ %w[sess_phone active], %w[sess_task pending] ])
      expect(data.fetch("setup_token")).to eq(shown)
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).not_to have_received(:end_live_sessions)
      expect(all_events).to be_empty
    end

    it "shows sessions as unknown when Clerk can't list them" do
      allow(clerk).to receive(:list_live_sessions).and_return(error: "Could not list Clerk sessions")

      current_setup

      expect(response.parsed_body.dig("data", "sessions")).to eq("state" => "unknown", "items" => [])
    end

    it "shows malformed or missing factor data as unknown, never as not set up, and gives no token to reset with" do
      clerk_account("user_target", enrolled.merge(
        "phone_numbers" => [ { "id" => "idn_phone" } ], "totp_enabled" => "yes", "passkeys" => [ { "name" => "no id" } ]
      ).except("backup_code_enabled"))

      current_setup

      data = response.parsed_body.fetch("data")
      expect(data.fetch("factors").transform_values { |factor| factor.fetch("state") })
        .to eq(TwoStepSignInReset::CATEGORIES.index_with { "unknown" })
      expect(data.fetch("setup_token")).to be_nil
    end

    it "refuses the same people the reset refuses" do
      foreign = create(:user, company: create(:company), role: "accountant", clerk_id: "user_foreign")
      current_setup(org_admin)
      expect(response).to have_http_status(:forbidden)
      current_setup(foreign)
      expect(response).to have_http_status(:not_found)
      current_setup(as: create(:user, company: company, role: "admin", clerk_id: "user_plain_admin"))
      expect(response).to have_http_status(:forbidden)
      expect(clerk).not_to have_received(:lookup_user)
    end

    it "says so when Clerk can't be reached" do
      @clerk_down = true

      current_setup

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body).to include("code" => "clerk_unavailable", "nothing_changed" => true)
    end
  end

  describe "a reset" do
    it "removes what the admin was shown, signs out every session, and records intent then outcome" do
      operation_id = SecureRandom.uuid
      allow(clerk).to receive(:disable_mfa) do |subject|
        expect(events(intent_action).count).to eq(1)
        expect(events(outcome_action)).to be_empty
        second_factors_off(accounts[subject]) && true
      end

      reset(identity_check_method: "in_person", operation_id: operation_id)

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("data")).to eq(
        "operation_id" => operation_id, "action" => "reset", "outcome" => "completed", "factors" => all_removed,
        "passkeys_removed" => 2, "sign_out" => { "status" => "signed_out", "sessions" => ended_sessions.map(&:stringify_keys) }
      )
      expect(clerk).to have_received(:disable_mfa).with("user_target").once
      expect(clerk).to have_received(:delete_passkey).with("user_target", "pk_one")
      expect(clerk).to have_received(:delete_passkey).with("user_target", "pk_two")
      expect(clerk).to have_received(:end_live_sessions).with("user_target").once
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
        "operation_id" => operation_id, "actor_user_id" => org_admin.id, "target_user_id" => target.id,
        "target_organization_id" => organization.id, "target_role" => "accountant", "target_clerk_id" => "user_target",
        "identity_verified" => true, "identity_check_method" => "in_person", "actor_session_check" => "clerk_backend_api",
        "sign_out_requested" => true,
        "confirmed_setup" => { "text_codes" => [ "idn_phone" ], "authenticator_app" => true, "backup_codes" => true,
                               "passkeys" => %w[pk_one pk_two] }
      )
      expect(outcome.action).to eq(outcome_action)
      expect(outcome.metadata).to include(
        "intent_id" => intent.id, "outcome" => "completed", "factors" => all_removed, "sessions" => "signed_out",
        "passkeys_removed" => 2, "sign_out_requested" => true,
        "session_results" => [ { "id" => "sess_phone", "status" => "active", "result" => "ended" },
                               { "id" => "sess_task", "status" => "pending", "result" => "ended" } ]
      )
    end

    it "keeps their sessions when the admin unticks sign out everywhere" do
      reset(sign_out: false)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "sign_out")).to eq("status" => "kept", "sessions" => [])
      expect(clerk).not_to have_received(:end_live_sessions)
      expect(events(intent_action).last.metadata).to include("sign_out_requested" => false)
      expect(events(outcome_action).last.metadata).to include("sessions" => "kept")
    end

    it "removes backup codes Clerk left behind" do
      allow(clerk).to receive(:disable_mfa) { |subject| second_factors_off(accounts[subject], keep_backup_codes: true) && true }

      reset

      expect(response).to have_http_status(:ok)
      expect(clerk).to have_received(:delete_backup_codes).with("user_target")
    end

    it "reports each category from the final read: removed, still present or not set up, and each session" do
      clerk_account("user_target", enrolled.merge("backup_code_enabled" => false))
      # Clerk leaves the authenticator app, refuses one passkey and one session.
      allow(clerk).to receive(:disable_mfa) do |subject|
        accounts[subject]["phone_numbers"].each { |phone| phone["reserved_for_second_factor"] = false }
        true
      end
      @kept_passkeys = [ "pk_two" ]
      stuck = [ ended_sessions.first, ended_sessions.last.merge(result: "still_live") ]
      allow(clerk).to receive(:end_live_sessions).and_return(listed: true, complete: true, sessions: stuck)

      reset

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body).to include("code" => "two_step_reset_incomplete")
      expect(response.parsed_body.fetch("data")).to include(
        "outcome" => "incomplete", "passkeys_removed" => 1,
        "factors" => { "text_codes" => "removed", "authenticator_app" => "still_present", "backup_codes" => "not_set_up",
                       "passkeys" => "still_present" }
      )
      expect(response.parsed_body.dig("data", "sign_out", "status")).to eq("incomplete")
      expect(response.parsed_body.dig("data", "sign_out", "sessions").pluck("result")).to eq(%w[ended still_live])
      expect(events(outcome_action).last.metadata).to include("outcome" => "incomplete", "sessions" => "incomplete")
    end

    it "reports a category unknown, never removed, when the final read is missing or malformed" do
      allow(clerk).to receive(:end_live_sessions) do
        accounts["user_target"]["totp_enabled"] = nil
        accounts["user_target"]["passkeys"] = "not a list"
        { listed: true, complete: true, sessions: ended_sessions }
      end

      reset

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body.dig("data", "factors")).to eq(
        "text_codes" => "removed", "authenticator_app" => "unknown", "backup_codes" => "removed", "passkeys" => "unknown"
      )

      clerk_account("user_target")
      allow(clerk).to receive(:end_live_sessions) do
        @clerk_down = true
        { listed: true, complete: true, sessions: ended_sessions }
      end
      reset
      expect(response.parsed_body.dig("data", "factors")).to eq(TwoStepSignInReset::CATEGORIES.index_with { "unknown" })
    end

    it "signs them out even when there's nothing left to remove" do
      clerk_account("user_target", cleared)

      reset

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data")).to include(
        "outcome" => "completed", "factors" => TwoStepSignInReset::CATEGORIES.index_with { "not_set_up" }
      )
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).to have_received(:end_live_sessions).with("user_target")
    end
  end

  describe "acting only on what the admin was shown" do
    it "changes nothing and shows the fresh setup when it changed since the admin checked" do
      shown_before = shown
      accounts["user_target"]["passkeys"] << { "id" => "pk_new" }

      reset(setup_token: shown_before)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "setup_changed", "nothing_changed" => true)
      expect(response.parsed_body.dig("setup", "factors", "passkeys")).to eq("state" => "set_up", "count" => 3)
      expect(response.parsed_body.dig("setup", "setup_token")).to eq(shown)
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).not_to have_received(:delete_passkey)
      expect(clerk).not_to have_received(:end_live_sessions)
      expect(all_events).to be_empty
    end

    it "refuses without a token, or with another person's" do
      other = create(:user, company: company, role: "accountant", clerk_id: "user_other")
      clerk_account("user_other")
      [ nil, "", shown(other) ].each do |token|
        reset(setup_token: token)
        expect(response).to have_http_status(:conflict), token.inspect
      end
      expect(clerk).not_to have_received(:disable_mfa)
    end

    it "changes nothing when part of the setup can't be read" do
      clerk_account("user_target", enrolled.merge("backup_code_enabled" => "true"))

      reset(setup_token: "anything")

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body).to include("code" => "setup_unreadable", "nothing_changed" => true)
      expect(clerk).not_to have_received(:disable_mfa)
      expect(all_events).to be_empty
    end

    it "changes nothing when the setup changes between the intent and the first change" do
      after_intent { accounts["user_target"]["totp_enabled"] = false }

      reset

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "setup_changed")
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).not_to have_received(:delete_passkey)
      expect(events(outcome_action).last.metadata).to include("outcome" => "refused", "refusal" => "setup_changed")
    end
  end

  describe "a second reset" do
    it "is a fresh, explicitly confirmed action against freshly read state, even with the same operation id" do
      operation_id = SecureRandom.uuid
      @kept_passkeys = [ "pk_two" ]
      first_shown = shown
      reset(operation_id: operation_id)
      expect(response).to have_http_status(:bad_gateway)

      # They set up an authenticator again before the admin tries again.
      accounts["user_target"]["totp_enabled"] = true

      # What the admin confirmed the first time no longer matches.
      reset(operation_id: operation_id, setup_token: first_shown)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "setup_changed")
      expect(response.parsed_body.dig("setup", "factors")).to include(
        "authenticator_app" => { "state" => "set_up" }, "passkeys" => { "state" => "set_up", "count" => 1 }
      )

      # Shown the fresh setup, the admin confirms it and resets again.
      @kept_passkeys = []
      reset(operation_id: operation_id, setup_token: response.parsed_body.dig("setup", "setup_token"))

      expect(response).to have_http_status(:ok), response.body
      expect(clerk).to have_received(:disable_mfa).twice
      expect(clerk).to have_received(:delete_passkey).with("user_target", "pk_two").twice
      expect(events(intent_action).last.metadata.fetch("confirmed_setup")).to eq(
        "text_codes" => [], "authenticator_app" => true, "backup_codes" => false, "passkeys" => [ "pk_two" ]
      )
      expect(events(intent_action).count).to eq(2)
      expect(events(outcome_action).pluck(Arel.sql("metadata ->> 'outcome'"))).to eq(%w[incomplete completed])
    end
  end

  describe "sign out everywhere on its own" do
    it "ends every session without touching two-step sign-in, and records intent then outcome" do
      operation_id = SecureRandom.uuid

      sign_out_everywhere(operation_id: operation_id)

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("data")).to include(
        "action" => "sign_out", "outcome" => "completed", "factors" => nil,
        "sign_out" => { "status" => "signed_out", "sessions" => ended_sessions.map(&:stringify_keys) }
      )
      expect(clerk).to have_received(:end_live_sessions).with("user_target").once
      expect(clerk).not_to have_received(:lookup_user)
      expect(clerk).not_to have_received(:disable_mfa)
      intent, outcome = AuditLog.where(record_type: "users", record_id: target.id).order(:id).to_a
      expect([ intent.action, outcome.action ]).to eq(sign_out_actions)
      expect([ intent, outcome ].map(&:organization_id).uniq).to eq([ organization.id ])
      expect(intent.metadata).to include("operation_id" => operation_id, "sign_out_requested" => true)
      expect(intent.metadata).not_to have_key("identity_verified")
      expect(outcome.metadata).to include("intent_id" => intent.id, "outcome" => "completed", "sessions" => "signed_out")
    end

    it "reports each session when one can't be ended, and is safe to run again" do
      stuck = [ ended_sessions.first, ended_sessions.last.merge(result: "still_live") ]
      allow(clerk).to receive(:end_live_sessions).and_return({ listed: true, complete: true, sessions: stuck },
        { listed: true, complete: true, sessions: [ ended_sessions.last ] })

      sign_out_everywhere
      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body.dig("data", "sign_out", "status")).to eq("incomplete")
      expect(response.parsed_body.dig("data", "sign_out", "sessions").pluck("id", "result"))
        .to eq([ %w[sess_phone ended], %w[sess_task still_live] ])

      sign_out_everywhere
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "sign_out", "status")).to eq("signed_out")
    end

    it "says unknown or failed when Clerk can't confirm or list the sessions" do
      allow(clerk).to receive(:end_live_sessions).and_return({ listed: true, complete: true, sessions: [ ended_sessions.first.merge(result: "unknown") ] },
        { listed: false, error: "Could not list Clerk sessions" })

      sign_out_everywhere
      expect(response.parsed_body.dig("data", "sign_out", "status")).to eq("unknown")
      sign_out_everywhere
      expect(response.parsed_body.dig("data", "sign_out")).to eq("status" => "failed", "sessions" => [])
    end

    it "needs the admin's fresh second factor and live session, but no identity check" do
      sign_out_everywhere(headers: bearer(org_admin.clerk_id, fva: [ 0, 11 ], two_factor_enabled: true))
      expect(response.parsed_body.dig("clerk_error", "metadata", "reverification", "level")).to eq("second_factor")

      allow(clerk).to receive(:session_active_for?).and_return(false)
      sign_out_everywhere
      expect(response.parsed_body).to include("code" => "admin_session_ended")
      expect(clerk).not_to have_received(:end_live_sessions)
    end

    it "refuses the same people the reset refuses" do
      sign_out_everywhere(org_admin)
      expect(response.parsed_body).to include("code" => "self_reset")
      sign_out_everywhere(super_admin)
      expect(response).to have_http_status(:not_found)
      sign_out_everywhere(as: create(:user, company: company, role: "admin", clerk_id: "user_plain_admin"))
      expect(response).to have_http_status(:forbidden)
      expect(clerk).not_to have_received(:end_live_sessions)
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
      expect(clerk).not_to have_received(:end_live_sessions)
    end

    it "says it may have partly run when the outcome can't be written" do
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

  describe "the organization the events are filed under" do
    it "is the person's organization read under the lock, not the one at the start of the request" do
      foreign = create(:user, company: create(:company), role: "accountant", clerk_id: "user_foreign")
      clerk_account("user_foreign")
      moved_to = create(:organization)
      @on_lookup = -> { foreign.update_columns(organization_id: moved_to.id) }

      reset(foreign, as: super_admin)

      expect(response).to have_http_status(:ok), response.body
      logs = AuditLog.where(record_type: "users", record_id: foreign.id)
      expect(logs.pluck(:action)).to contain_exactly(intent_action, outcome_action)
      expect(logs.pluck(:organization_id).uniq).to eq([ moved_to.id ])
      expect(logs.find_by(action: intent_action).metadata).to include("target_organization_id" => moved_to.id)
    end

    it "writes nothing when the person moved out of the admin's organization before the intent" do
      moved_to = create(:organization)
      @on_lookup = -> { target.update_columns(organization_id: moved_to.id) }

      reset

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "changed", "nothing_changed" => true)
      expect(all_events).to be_empty
      expect(clerk).not_to have_received(:disable_mfa)
    end
  end

  describe "rechecking right before the first change" do
    it "stops, without writing anything, when the admin's access changed before the intent" do
      org = organization
      [
        -> { org_admin.update_columns(role: User.roles.fetch("manager")) },
        -> { org_admin.update_columns(active: false) },
        -> { org.update_columns(status: "inactive") },
        -> { target.update_columns(clerk_id: "user_someone_else") }
      ].each do |change|
        allow(clerk).to receive(:lookup_user).with("user_target") do
          change.call
          { user: accounts["user_target"].deep_dup }
        end

        reset

        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "changed", "nothing_changed" => true)
        org_admin.update_columns(role: User.roles.fetch("org_admin"), active: true)
        org.update_columns(status: "active")
        target.update_columns(clerk_id: "user_target")
      end
      expect(clerk).not_to have_received(:disable_mfa)
      expect(all_events).to be_empty
    end

    it "stops inside the lock when the admin lost the role, was deactivated, or their organization was suspended after the intent" do
      org = organization
      [
        -> { org_admin.update_columns(role: User.roles.fetch("manager")) },
        -> { org_admin.update_columns(active: false) },
        -> { org.update_columns(status: "inactive") },
        -> { target.update_columns(organization_id: create(:organization).id) }
      ].each do |change|
        after_intent(&change)

        reset

        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "changed", "nothing_changed" => true)
        expect(events(outcome_action).last).to have_attributes(organization_id: org.id)
        expect(events(outcome_action).last.metadata).to include("outcome" => "refused", "refusal" => "changed")
        org_admin.update_columns(role: User.roles.fetch("org_admin"), active: true)
        org.update_columns(status: "active")
        target.update_columns(organization_id: org.id)
      end
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).not_to have_received(:delete_passkey)
      expect(clerk).not_to have_received(:end_live_sessions)
    end

    it "lets a super admin reset while their own organization is inactive" do
      super_admin.organization.update_columns(status: "inactive")
      other_super = create(:user, company: company, role: "super_admin", clerk_id: "user_other_super")
      clerk_account("user_other_super")

      reset(other_super, as: super_admin)

      expect(response).to have_http_status(:ok), response.body
    end
  end

  describe "one action per person at a time" do
    it "refuses a second reset or sign-out while another holds the person's lock" do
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
      sign_out_everywhere
      expect(response.parsed_body).to include("code" => "busy")

      expect(clerk).not_to have_received(:lookup_user)
      expect(clerk).not_to have_received(:end_live_sessions)
      expect(all_events).to be_empty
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
      expect(clerk).not_to have_received(:end_live_sessions)
      expect(all_events).to be_empty
    end

    it "changes nothing when Clerk can't be reached" do
      @clerk_down = true

      reset

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body).to include("code" => "clerk_unavailable", "nothing_changed" => true)
      expect(clerk).not_to have_received(:disable_mfa)
      expect(all_events).to be_empty
    end
  end
end
