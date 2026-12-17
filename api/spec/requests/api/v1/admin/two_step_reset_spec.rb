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
    { "id" => "user_target", "updated_at" => 1_764_900_000_000, "two_factor_enabled" => true, "totp_enabled" => true,
      "backup_code_enabled" => true,
      "phone_numbers" => [ { "id" => "idn_phone", "reserved_for_second_factor" => true } ],
      "passkeys" => [ { "id" => "pk_one" }, { "id" => "pk_two" } ] }
  end
  let(:cleared) do
    enrolled.merge("two_factor_enabled" => false, "totp_enabled" => false, "backup_code_enabled" => false,
      "phone_numbers" => [], "passkeys" => [])
  end
  let(:leftover_phone) do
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
  # changes it, updated_at included. @clerk_down makes every lookup fail, @on_lookup runs before
  # each lookup, and Clerk refuses to delete the passkeys in @kept_passkeys.
  let(:accounts) { {} }

  def clerk_account(subject, account = enrolled)
    accounts[subject] = account.deep_dup.merge("id" => subject)
  end

  # Clerk moves updated_at whenever it changes someone's factors.
  def touch(account) = account["updated_at"] += 1_000

  def second_factors_off(account, keep_backup_codes: false)
    touch(account)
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
    allow(clerk).to receive(:delete_phone_number) do |id|
      next false if @kept_phone_numbers&.include?(id)

      owners = accounts.values.select { |account| account["phone_numbers"].any? { |phone| phone["id"] == id } }
      next :absent if owners.empty?

      owners.each do |owner|
        touch(owner)
        owner["phone_numbers"].reject! { |phone| phone["id"] == id }
      end
      :deleted
    end
    allow(clerk).to receive(:delete_passkey) do |subject, id|
      next false if @kept_passkeys&.include?(id)
      next :absent unless accounts[subject]["passkeys"].any? { |passkey| passkey["id"] == id }

      touch(accounts[subject])
      accounts[subject]["passkeys"].reject! { |passkey| passkey["id"] == id }
      :deleted
    end
    allow(clerk).to receive(:delete_backup_codes) do |subject|
      touch(accounts[subject])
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

  # The setup_token Payroll gives this admin for what Clerk shows the person
  # right now, as the dialog gets it before the admin confirms.
  def shown(user = target, as: org_admin, organization_id: user.organization_id)
    return "never-shown" unless accounts[user.clerk_id]

    bound_to = Struct.new(:id, :organization_id).new(user.id, organization_id)
    TwoStepSignInReset.setup_token(as, bound_to, user.clerk_id, TwoStepSignInReset.factor_revision(accounts[user.clerk_id]))
  end

  def revision(user = target) = TwoStepSignInReset.factor_revision(accounts[user.clerk_id])

  def token_claims(token) = TwoStepSignInReset.verified_setup_claims(token)

  def reset(user = target, as: org_admin, headers: stepped_up(as), operation_id: SecureRandom.uuid, setup_token: shown(user, as: as),
    **params)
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
      # Before touching the person, and again right before the first Clerk change.
      expect(clerk).to have_received(:session_active_for?).with("sess_user_org_admin", "user_org_admin").twice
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
        "text_codes" => { "state" => "set_up", "count" => 1 }, "phone_numbers" => { "state" => "set_up", "count" => 1 },
        "authenticator_app" => { "state" => "set_up" }, "backup_codes" => { "state" => "set_up" },
        "passkeys" => { "state" => "set_up", "count" => 2 }
      )
      expect(data.fetch("sessions")).to include("state" => "known")
      expect(data.dig("sessions", "items").pluck("id", "status")).to eq([ %w[sess_phone active], %w[sess_task pending] ])
      expect(token_claims(data.fetch("setup_token"))).to eq(
        "actor_id" => org_admin.id, "user_id" => target.id, "organization_id" => organization.id, "subject" => "user_target",
        "revision" => revision
      )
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
        "phone_numbers_removed" => 1, "passkeys_removed" => 2,
        "sign_out" => { "status" => "signed_out", "sessions" => ended_sessions.map(&:stringify_keys) }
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
        "confirmed_setup" => { "text_codes" => [ "idn_phone" ], "phone_numbers" => [ "idn_phone" ],
                               "authenticator_app" => true, "backup_codes" => true, "passkeys" => %w[pk_one pk_two] },
        "confirmed_factor_revision" => TwoStepSignInReset.factor_revision(enrolled)
      )
      expect(outcome.action).to eq(outcome_action)
      expect(outcome.metadata).to include(
        "intent_id" => intent.id, "outcome" => "completed", "factors" => all_removed, "sessions" => "signed_out",
        "passkeys_removed" => 2, "sign_out_requested" => true,
        "session_results" => [ { "id" => "sess_phone", "status" => "active", "result" => "ended" },
                               { "id" => "sess_task", "status" => "pending", "result" => "ended" } ]
      )
    end

    it "commits the intent's own transaction before the first Clerk change, which runs in a later one" do
      intent_transaction = nil
      after_intent { intent_transaction = ActiveRecord::Base.connection.current_transaction }
      allow(clerk).to receive(:disable_mfa) do |subject|
        expect(intent_transaction.state).to be_committed
        expect(ActiveRecord::Base.connection.current_transaction).not_to equal(intent_transaction)
        second_factors_off(accounts[subject]) && true
      end

      reset

      expect(response).to have_http_status(:ok), response.body
      expect(clerk).to have_received(:disable_mfa).once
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
        "outcome" => "incomplete", "phone_numbers_removed" => 1, "passkeys_removed" => 1,
        "factors" => { "text_codes" => "removed", "phone_numbers" => "removed", "authenticator_app" => "still_present",
                       "backup_codes" => "not_set_up", "passkeys" => "still_present" }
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
        "text_codes" => "removed", "phone_numbers" => "removed", "authenticator_app" => "unknown",
        "backup_codes" => "removed", "passkeys" => "unknown"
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
      expect(token_claims(response.parsed_body.dig("setup", "setup_token"))).to include("revision" => revision)
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).not_to have_received(:delete_passkey)
      expect(clerk).not_to have_received(:end_live_sessions)
      expect(all_events).to be_empty
    end

    it "refuses without a token, or with one given for another person, admin or organization, or tampered with" do
      other = create(:user, company: company, role: "accountant", clerk_id: "user_other")
      other_admin = create(:user, company: company, role: "org_admin", clerk_id: "user_other_admin")
      clerk_account("user_other")
      genuine = shown
      payload, digest = genuine.split("--")
      [
        nil, "",
        shown(other),
        shown(as: other_admin),
        shown(organization_id: create(:organization).id),
        "#{payload.reverse}--#{digest}",
        "#{payload}--#{digest.reverse}",
        Rails.application.message_verifier("other").generate(token_claims(genuine))
      ].each do |token|
        reset(setup_token: token)
        expect(response).to have_http_status(:conflict), token.inspect
        expect(response.parsed_body).to include("code" => "setup_stale", "nothing_changed" => true)
        expect(token_claims(response.parsed_body.dig("setup", "setup_token"))).to include("actor_id" => org_admin.id)
      end
      expect(clerk).not_to have_received(:disable_mfa)
      expect(all_events).to be_empty
    end

    it "refuses a token more than five minutes old" do
      token = shown
      travel(TwoStepSignInReset::SETUP_TOKEN_LIFETIME + 1.second) do
        reset(setup_token: token)
      end

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "setup_stale", "nothing_changed" => true)
      expect(clerk).not_to have_received(:disable_mfa)
      expect(all_events).to be_empty
    end

    it "refuses after an authenticator was replaced, even though every factor reads the same" do
      token = shown
      # Another admin reset them and they set up a new authenticator app:
      # the same flags, a new revision.
      touch(accounts["user_target"])

      reset(setup_token: token)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "setup_changed", "nothing_changed" => true)
      expect(token_claims(response.parsed_body.dig("setup", "setup_token"))).to include("revision" => revision)
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).not_to have_received(:delete_passkey)
      expect(all_events).to be_empty
    end

    it "gives no token when Clerk's answer lacks the factor revision" do
      clerk_account("user_target", enrolled.except("updated_at"))

      current_setup
      expect(response.parsed_body.dig("data", "setup_token")).to be_nil
      reset(setup_token: "anything")
      expect(response.parsed_body).to include("code" => "setup_unreadable")
    end

    it "changes nothing when part of the setup can't be read" do
      clerk_account("user_target", enrolled.merge("backup_code_enabled" => "true"))

      reset(setup_token: "anything")

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body).to include("code" => "setup_unreadable", "nothing_changed" => true)
      expect(clerk).not_to have_received(:disable_mfa)
      expect(all_events).to be_empty
    end

    it "changes nothing when the setup or its revision changes between the intent and the first change" do
      [ -> { accounts["user_target"]["totp_enabled"] = false }, -> { touch(accounts["user_target"]) } ].each do |change|
        clerk_account("user_target")
        after_intent(&change)

        reset

        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "setup_changed")
        expect(events(outcome_action).last.metadata).to include("outcome" => "refused", "refusal" => "setup_changed")
      end
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).not_to have_received(:delete_passkey)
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
      touch(accounts["user_target"])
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
        "text_codes" => [], "phone_numbers" => [], "authenticator_app" => true, "backup_codes" => false, "passkeys" => [ "pk_two" ]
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
    it "is the person's organization read under the lock, which must be the one the setup was shown for" do
      foreign_company = create(:company)
      foreign = create(:user, company: foreign_company, role: "accountant", clerk_id: "user_foreign")
      clerk_account("user_foreign")

      reset(foreign, as: super_admin)

      expect(response).to have_http_status(:ok), response.body
      logs = AuditLog.where(record_type: "users", record_id: foreign.id)
      expect(logs.pluck(:action)).to contain_exactly(intent_action, outcome_action)
      expect(logs.pluck(:organization_id).uniq).to eq([ foreign_company.organization_id ])
      expect(logs.find_by(action: intent_action).metadata).to include("target_organization_id" => foreign_company.organization_id)

      # Moved to another organization after the admin was shown their setup.
      AuditLog.where(record_type: "users", record_id: foreign.id).count.then do |before|
        moved_to = create(:organization)
        @on_lookup = -> { foreign.update_columns(organization_id: moved_to.id) }
        reset(foreign, as: super_admin)

        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body).to include("code" => "changed", "nothing_changed" => true)
        expect(AuditLog.where(record_type: "users", record_id: foreign.id).count).to eq(before)
      end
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

    it "stops right before the first Clerk change when the admin's own session ended or can't be confirmed while the request waited" do
      { false => [ :forbidden, "admin_session_ended" ], nil => [ :service_unavailable, "admin_session_unverified" ] }
        .each do |answer, (status, code)|
          # Live for the controller's check, then not under the lock.
          allow(clerk).to receive(:session_active_for?).and_return(true, answer)
          clerk_account("user_target")
          reset
          expect(response).to have_http_status(status), response.body
          expect(response.parsed_body).to include("code" => code, "nothing_changed" => true)
          expect(events(outcome_action).last.metadata).to include("outcome" => "refused", "refusal" => code)

          allow(clerk).to receive(:session_active_for?).and_return(true, answer)
          sign_out_everywhere
          expect(response).to have_http_status(status), response.body
          expect(response.parsed_body).to include("code" => code)
          expect(events(TwoStepSignInReset::SIGN_OUT_OUTCOME_ACTION).last.metadata).to include("refusal" => code)
        end
      expect(clerk).to have_received(:session_active_for?).with("sess_user_org_admin", "user_org_admin").exactly(8).times
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).not_to have_received(:delete_passkey)
      expect(clerk).not_to have_received(:end_live_sessions)
    end

    it "locks the organizations before the users, in the order a company transfer takes them" do
      foreign = create(:user, company: create(:company), role: "accountant", clerk_id: "user_foreign")
      clerk_account("user_foreign")
      locks = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        sql = payload[:sql]
        locks << :organizations if sql.include?('FROM "organizations"') && sql.include?("FOR SHARE")
        locks << :users if sql.include?('FROM "users"') && sql.include?("FOR NO KEY UPDATE")
      end

      reset(foreign, as: super_admin)

      expect(response).to have_http_status(:ok), response.body
      # Once for the intent, once for the Clerk changes.
      expect(locks).to eq(%i[organizations users organizations users])
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
    end

    it "answers a deadlock or lock timeout with a clean busy refusal and no Clerk change" do
      [ ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout ].each do |error|
        allow_any_instance_of(Organization.all.class).to receive(:lock).and_wrap_original do |original, *args|
          raise error, "simulated" if args == [ "FOR SHARE" ]

          original.call(*args)
        end

        reset
        expect(response).to have_http_status(:conflict), "#{error}: #{response.body}"
        expect(response.parsed_body).to include("code" => "busy", "nothing_changed" => true)
      end
      expect(clerk).not_to have_received(:disable_mfa)
      expect(all_events).to be_empty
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

  describe "freeing phone numbers on reset" do
    it "deletes attached phone numbers so they can be reused on another login" do
      reset

      expect(response).to have_http_status(:ok), response.body
      expect(clerk).to have_received(:delete_phone_number).with("idn_phone")
      expect(accounts["user_target"]["phone_numbers"]).to be_empty
      expect(response.parsed_body.dig("data", "factors", "phone_numbers")).to eq("removed")
      expect(response.parsed_body.dig("data", "phone_numbers_removed")).to eq(1)
    end

    it "still removes a leftover unreserved phone number from an earlier reset (user 25 case)" do
      clerk_account("user_target", leftover_phone)

      current_setup
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "factors", "text_codes", "state")).to eq("not_set_up")
      expect(response.parsed_body.dig("data", "factors", "phone_numbers")).to eq("state" => "set_up", "count" => 1)

      reset(sign_out: false)
      expect(response).to have_http_status(:ok), response.body
      expect(clerk).to have_received(:delete_phone_number).with("idn_phone")
      expect(accounts["user_target"]["phone_numbers"]).to be_empty
      expect(response.parsed_body.dig("data", "factors", "phone_numbers")).to eq("removed")
    end

    it "marks the reset incomplete when Clerk leaves the phone number on the account" do
      @kept_phone_numbers = [ "idn_phone" ]

      reset

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body).to include("code" => "two_step_reset_incomplete")
      expect(response.parsed_body.dig("data", "factors", "phone_numbers")).to eq("still_present")
    end
  end

  describe "POST /api/v1/admin/users/lookup_phone_number" do
    before do
      allow(clerk).to receive(:configured?).and_return(true)
      allow(clerk).to receive(:users_with_phone_number).and_return([])
    end

    it "normalizes a 10-digit Guam/US phone number, returns matching manageable logins, and audits only last 4" do
      allow(clerk).to receive(:users_with_phone_number).with("+16715550108").and_return([
        {
          "id" => target.clerk_id,
          "phone_numbers" => [ { "id" => "idn_phone", "phone_number" => "+16715550108", "reserved_for_second_factor" => false } ]
        }
      ])

      post "/api/v1/admin/users/lookup_phone_number",
        params: { phone_number: "(671) 555-0108" },
        headers: stepped_up(org_admin),
        as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(response.headers["Cache-Control"]).to include("no-store")
      data = response.parsed_body.fetch("data")
      expect(data["phone_number"]).to eq("+16715550108")
      expect(data["matches"]).to eq([
        {
          "in_payroll" => true,
          "outside_scope" => false,
          "id" => target.id,
          "name" => target.name,
          "email" => target.email,
          "role" => target.role,
          "active" => true,
          "can_reset_two_step" => true,
          "reserved_for_second_factor" => false
        }
      ])

      audit = AuditLog.find_by!(action: "users#phone_number_lookup")
      expect(audit.metadata).to include("phone_last_4" => "0108", "match_count" => 1)
      expect(audit.metadata.to_json).not_to include("6715550108")
    end

    it "does not leak outside-scope logins to org_admin while allowing super_admin to see Clerk-only logins" do
      allow(clerk).to receive(:users_with_phone_number).with("+16715550199").and_return([
        {
          "id" => "user_external_super",
          "first_name" => "Outside",
          "last_name" => "Owner",
          "primary_email_address_id" => "em_1",
          "email_addresses" => [ { "id" => "em_1", "email_address" => "owner@other.test" } ],
          "phone_numbers" => [ { "id" => "idn_9", "phone_number" => "+16715550199", "reserved_for_second_factor" => true } ]
        }
      ])

      post "/api/v1/admin/users/lookup_phone_number",
        params: { phone_number: "671-555-0199" },
        headers: stepped_up(org_admin),
        as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "matches")).to eq([
        { "in_payroll" => false, "outside_scope" => true }
      ])

      post "/api/v1/admin/users/lookup_phone_number",
        params: { phone_number: "+16715550199" },
        headers: stepped_up(super_admin),
        as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "matches")).to eq([
        {
          "in_payroll" => false,
          "outside_scope" => false,
          "name" => "Outside Owner",
          "email" => "owner@other.test",
          "reserved_for_second_factor" => true
        }
      ])
    end

    it "forbids non-admin roles and rejects invalid phone numbers" do
      post "/api/v1/admin/users/lookup_phone_number",
        params: { phone_number: "671-555-0108" },
        headers: stepped_up(target),
        as: :json
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/users/lookup_phone_number",
        params: { phone_number: "not-a-phone" },
        headers: stepped_up(org_admin),
        as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("invalid_phone_number")
    end
  end

  # A phone-only employee (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md): the sign-in
  # phone is the login itself, and a call to it proves nothing a swapped SIM
  # couldn't.
  describe "a phone-only employee app login" do
    let(:phone_login) do
      User.create!(role: :portal_employee, company: company, name: "Riley Santos", email: nil,
        sign_in_phone_e164: "+16715550123", clerk_id: "user_phone", invitation_status: "accepted")
    end

    before do
      clerk_account("user_phone", enrolled.merge("phone_numbers" => [
        { "id" => "idn_sign_in", "phone_number" => "+16715550123", "reserved_for_second_factor" => false },
        { "id" => "idn_second", "phone_number" => "+16715550777", "reserved_for_second_factor" => true }
      ]))
    end

    it "is refused for a phone login, which staff recover in person with Replace phone login" do
      %w[phone_call_on_file in_person].each do |method|
        reset(phone_login, identity_check_method: method)

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body).to include("code" => "phone_login_use_replace", "nothing_changed" => true)
      end
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).not_to have_received(:delete_phone_number)
    end

    it "would still never list the sign-in phone for removal, even reserved" do
      account = accounts["user_phone"].deep_dup
      account["phone_numbers"].first["reserved_for_second_factor"] = true
      inventory = TwoStepSignInReset.inventory(account, keep_phone: "+16715550123")
      expect(inventory["phone_numbers"]).to eq([ "idn_second" ])
    end

    it "is refused by the service itself, not only the endpoint" do
      expect {
        TwoStepSignInReset.new(actor: org_admin, user: phone_login, operation_id: SecureRandom.uuid, actor_session_id: "sess_x",
          identity_check_method: "in_person", clerk: clerk).call
      }.to raise_error(TwoStepSignInReset::Refused) { |e| expect(e.code).to eq(:phone_login_use_replace) }
      expect(clerk).not_to have_received(:disable_mfa)
    end
  end
end
