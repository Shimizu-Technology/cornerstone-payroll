# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Resetting someone's two-step sign-in", type: :request do
  include EmployeeLinkHelpers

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
  let(:confirmation) { { identity_verified: true, identity_check_method: "phone_call_on_file" } }

  before do
    allow(clerk).to receive(:lookup_user).with("user_target").and_return({ user: enrolled }, { user: cleared })
    allow(clerk).to receive(:disable_mfa).and_return(true)
    allow(clerk).to receive(:delete_passkey).and_return(true)
    allow(clerk).to receive(:delete_backup_codes).and_return(true)
    allow(clerk).to receive(:revoke_user_sessions).and_return(success: true, revoked: 2)
  end

  # A token whose second factor was verified just now.
  def stepped_up(actor, **claims)
    bearer(actor.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true, **claims)
  end

  def reset(user = target, as: org_admin, headers: stepped_up(as), **params)
    post "/api/v1/admin/users/#{user.id}/reset_two_step", params: confirmation.merge(params), headers: headers, as: :json
  end

  describe "who can reset whom" do
    it "lets an organization admin reset staff, client and employee app logins in their firm" do
      client = create(:user, company: company, role: "client", clerk_id: "user_client", email: "client@example.test")
      CompanyAssignment.create!(user: client, company: company)
      employee = create(:user, company: company, role: "portal_employee", clerk_id: "user_employee")
      manager = create(:user, company: company, role: "manager", clerk_id: "user_manager")

      [ target, client, employee, manager ].each do |user|
        allow(clerk).to receive(:lookup_user).with(user.clerk_id)
          .and_return({ user: enrolled.merge("id" => user.clerk_id) }, { user: cleared.merge("id" => user.clerk_id) })
        reset(user)
        expect(response).to have_http_status(:ok), "#{user.role}: #{response.body}"
      end
    end

    it "lets a super admin reset another super admin, and anyone in another firm" do
      other_super = create(:user, company: company, role: "super_admin", clerk_id: "user_other_super")
      foreign = create(:user, company: create(:company), role: "org_admin", clerk_id: "user_foreign")
      [ other_super, foreign ].each do |user|
        allow(clerk).to receive(:lookup_user).with(user.clerk_id)
          .and_return({ user: enrolled.merge("id" => user.clerk_id) }, { user: cleared.merge("id" => user.clerk_id) })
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
        expect(response.parsed_body).to include("code" => "self_reset")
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
  end

  describe "the admin's own second factor" do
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
  end

  describe "the identity check" do
    it "requires the confirmation and a phone-or-in-person method" do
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
      expect(clerk).not_to have_received(:lookup_user)
      expect(AuditLog.where(action: "users#two_step_reset")).to be_empty
    end
  end

  describe "a reset" do
    it "removes every factor and passkey, signs them out, and records a security event" do
      reset(identity_check_method: "in_person")

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("data")).to eq(
        "outcome" => "completed", "passkeys_removed" => 2, "sessions_revoked" => 2,
        "steps" => { "second_factors" => "removed", "passkeys" => "removed", "sessions" => "signed_out" }
      )
      expect(clerk).to have_received(:disable_mfa).with("user_target")
      expect(clerk).to have_received(:delete_passkey).with("user_target", "pk_one")
      expect(clerk).to have_received(:delete_passkey).with("user_target", "pk_two")
      expect(clerk).to have_received(:revoke_user_sessions).with("user_target")
      expect(clerk).not_to have_received(:delete_backup_codes)

      log = AuditLog.find_by!(action: "users#two_step_reset")
      expect(log).to have_attributes(user_id: org_admin.id, record_type: "users", record_id: target.id,
        organization_id: organization.id, event_category: "security", subject_name: target.name)
      expect(log.created_at).to be_within(1.minute).of(Time.current)
      expect(log.metadata).to eq(
        "outcome" => "completed", "target_role" => "accountant", "identity_verified" => true,
        "identity_check_method" => "in_person", "sign_out_requested" => true, "sessions_revoked" => true,
        "sessions_revoked_count" => 2, "passkeys_removed" => 2,
        "steps" => { "second_factors" => "removed", "passkeys" => "removed", "sessions" => "signed_out" }
      )
      expect(AuditLog.where(record_id: target.id, record_type: "users").count).to eq(1)
    end

    it "keeps their sessions when the admin unticks sign out everywhere" do
      reset(sign_out: false)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "steps", "sessions")).to eq("kept")
      expect(clerk).not_to have_received(:revoke_user_sessions)
      expect(AuditLog.find_by!(action: "users#two_step_reset").metadata)
        .to include("sign_out_requested" => false, "sessions_revoked" => false)
    end

    it "removes backup codes Clerk left behind" do
      allow(clerk).to receive(:lookup_user).with("user_target")
        .and_return({ user: enrolled }, { user: cleared.merge("backup_code_enabled" => true) }, { user: cleared })

      reset

      expect(response).to have_http_status(:ok)
      expect(clerk).to have_received(:delete_backup_codes).with("user_target")
    end

    it "reports each step that didn't finish and audits what did" do
      allow(clerk).to receive(:delete_passkey).with("user_target", "pk_two").and_return(false)
      allow(clerk).to receive(:lookup_user).with("user_target")
        .and_return({ user: enrolled }, { user: cleared.merge("passkeys" => [ { "id" => "pk_two" } ]) })
      allow(clerk).to receive(:revoke_user_sessions).and_return(success: false, error: "Could not list Clerk sessions")

      reset

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body).to include("code" => "two_step_reset_incomplete")
      expect(response.parsed_body.fetch("data")).to include(
        "outcome" => "incomplete", "passkeys_removed" => 1,
        "steps" => { "second_factors" => "removed", "passkeys" => "failed", "sessions" => "failed" }
      )
      expect(AuditLog.find_by!(action: "users#two_step_reset").metadata)
        .to include("outcome" => "incomplete", "sessions_revoked" => false)
    end

    it "doesn't report a removal the read-back contradicts" do
      allow(clerk).to receive(:lookup_user).with("user_target").and_return({ user: enrolled }, { user: enrolled })

      reset

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body.dig("data", "steps")).to include("second_factors" => "failed", "passkeys" => "failed")
    end

    it "reports a Clerk refusal of the MFA reset" do
      allow(clerk).to receive(:disable_mfa).and_return(false)

      reset

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body.dig("data", "steps", "second_factors")).to eq("failed")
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
      allow(clerk).to receive(:lookup_user).with("user_target").and_return(missing: true)

      reset

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "clerk_account_not_found")
    end

    it "changes nothing for someone with no two-step sign-in or passkey" do
      allow(clerk).to receive(:lookup_user).with("user_target").and_return(user: cleared)

      reset

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "nothing_enrolled")
      expect(clerk).not_to have_received(:disable_mfa)
      expect(clerk).not_to have_received(:revoke_user_sessions)
      expect(AuditLog.where(action: "users#two_step_reset")).to be_empty
    end

    it "changes nothing when Clerk can't be reached" do
      allow(clerk).to receive(:lookup_user).with("user_target").and_return(nil)

      reset

      expect(response).to have_http_status(:bad_gateway)
      expect(response.parsed_body).to include("code" => "clerk_unavailable")
      expect(clerk).not_to have_received(:disable_mfa)
    end
  end
end
