# frozen_string_literal: true

require "rails_helper"

RSpec.describe CableTicketService do
  describe ".issue!" do
    it "rejects direct issuance for unverified staff even without an HTTP controller" do
      user = create(:user, role: :admin)
      allow(MfaPolicy).to receive(:enabled?).and_return(true)
      request = instance_double(ActionDispatch::Request, request_id: "cable-issue",
        remote_ip: "192.0.2.52", user_agent: "Cable issuance spec")

      expect do
        described_class.issue!(user: user, company_id: user.company_id,
          clerk_token_payload: { "fva" => [ 5, -1 ], "two_factor_enabled" => true },
          request: request)
      end.to raise_error(MfaPolicy::VerificationRequired)

      expect(CableConnectionTicket.count).to eq(0)
      expect(AuditLog.last).to have_attributes(
        action: "authentication#mfa_required_denied", event_category: "security", metadata: { "source" => "cable_ticket" },
        request_id: "cable-issue", subject_name: user.name, ip_address: "192.0.2.52", user_agent: "Cable issuance spec"
      )
    end

    it "marks a ticket MFA verified only when the session has a second factor enrolled" do
      user = create(:user, role: :admin)
      allow(MfaPolicy).to receive(:enabled?).and_return(true)
      payload = { "fva" => [ 1, 0 ] }

      expect do
        described_class.issue!(user: user, company_id: user.company_id, clerk_token_payload: payload)
      end.to raise_error(MfaPolicy::VerificationRequired)
      expect(CableConnectionTicket.count).to eq(0)

      payload["two_factor_enabled"] = true
      ticket = described_class.issue!(user: user, company_id: user.company_id, clerk_token_payload: payload)
      expect(described_class.consume(ticket)).to include("mfa_verified" => true)
    end

    it "does not honor the development auth bypass in production" do
      user = create(:user, role: :admin)
      allow(MfaPolicy).to receive(:enabled?).and_return(true)
      allow(Rails.env).to receive(:production?).and_return(true)

      expect do
        described_class.issue!(user: user, company_id: user.company_id, auth_disabled: true)
      end.to raise_error(MfaPolicy::VerificationRequired)
    end

    it "removes stale consumed or expired tickets before issuing a new ticket" do
      company = create(:company)
      user = create(:user, company: company)
      create(:cable_connection_ticket, user: user, company: company, expires_at: 2.days.ago)
      create(:cable_connection_ticket, user: user, company: company, expires_at: 1.hour.from_now, used_at: 1.minute.ago)
      active = create(:cable_connection_ticket, user: user, company: company, expires_at: 1.hour.from_now)

      ticket = described_class.issue!(user: user, company_id: company.id)

      expect(ticket).to be_present
      expect(CableConnectionTicket.exists?(active.id)).to be(true)
      expect(CableConnectionTicket.count).to eq(2)
    end

    it "stores only a digest of the raw ticket" do
      company = create(:company)
      user = create(:user, company: company)

      ticket = described_class.issue!(user: user, company_id: company.id)
      stored_ticket = CableConnectionTicket.last

      expect(stored_ticket.token_digest).not_to eq(ticket)
      expect(stored_ticket.token_digest).to eq(described_class.token_digest(ticket))
    end
  end

  describe ".consume" do
    it "ignores non-string query values" do
      expect(described_class.consume([ "ticket" ])).to be_nil
      expect(described_class.consume({ "ticket" => "nested" })).to be_nil
    end

    it "consumes a ticket only once" do
      company = create(:company)
      user = create(:user, company: company)
      ticket = described_class.issue!(user: user, company_id: company.id)

      expect(described_class.consume(ticket)).to include("user_id" => user.id, "company_id" => company.id)
      expect(described_class.consume(ticket)).to be_nil
    end

    it "binds tickets to the issuing Clerk session digest and refuses consumption after an assisted W-4 handoff fences that session" do
      company = create(:company, demo: true)
      user = create(:user, company: company, organization: company.organization, role: :org_admin)
      employee = create(:employee, company: company, ssn_encrypted: "900-43-4111")
      sid = "sess_cable_handoff_fence"
      fresh_sid = "sess_cable_fresh_signin"

      pre_handoff_ticket = described_class.issue!(
        user: user,
        company_id: company.id,
        clerk_token_payload: { "sid" => sid }
      )
      stored = CableConnectionTicket.last
      expect(stored.session_ref_sha256).to eq(Digest::SHA256.hexdigest(sid))
      expect(stored.session_ref_sha256).not_to eq(sid)

      # Fence the issuing Clerk session via an assisted W-4 session that entered redemption.
      now = Time.current
      EmployeeW4AssistedSession.create!(
        company: company,
        employee: employee,
        form_kind: "w4",
        form_year: 2026,
        assisted_by_user: user,
        assisted_by_role: "cornerstone_staff",
        launch_grant_digest: Digest::SHA256.hexdigest("grant_cable_fence_1"),
        launch_grant_expires_at: now + 2.minutes,
        redemption_attempted_at: now,
        assisted_id_type: "guam_driver_license",
        assisted_id_attested_at: now,
        manager_step_up_at: now,
        manager_auth_level: "second_factor",
        manager_session_ref_sha256: Digest::SHA256.hexdigest(sid),
        device_ip_address: "127.0.0.1",
        device_user_agent: "RSpec",
        status: "pending_handoff",
        started_at: now,
        expires_at: now + 30.minutes,
        visited_steps: {}
      )

      # Pre-handoff ticket is burned and rejected on consume.
      expect(described_class.consume(pre_handoff_ticket)).to be_nil
      expect(stored.reload.used_at).to be_present

      # Issuing a new ticket with the fenced session is also refused.
      expect do
        described_class.issue!(user: user, company_id: company.id, clerk_token_payload: { "sid" => sid })
      end.to raise_error(described_class::SessionFenced)

      # A fresh sign-in with a new Clerk sid still issues and consumes normally.
      fresh_ticket = described_class.issue!(
        user: user,
        company_id: company.id,
        clerk_token_payload: { "sid" => fresh_sid }
      )
      expect(described_class.consume(fresh_ticket)).to include(
        "user_id" => user.id,
        "company_id" => company.id,
        "session_ref_sha256" => Digest::SHA256.hexdigest(fresh_sid)
      )
    end

    it "refuses a legacy digest-less ticket whose user is fenced at or after issuance while preserving unfenced users" do
      company = create(:company, demo: true)
      facilitator = create(:user, company: company, organization: company.organization, role: :org_admin)
      other_user = create(:user, company: company, organization: company.organization, role: :org_admin)
      employee = create(:employee, company: company, ssn_encrypted: "900-43-4119")

      legacy_ticket = described_class.issue!(user: facilitator, company_id: company.id)
      unfenced_ticket = described_class.issue!(user: other_user, company_id: company.id)
      stored_legacy = CableConnectionTicket.find_by!(token_digest: described_class.token_digest(legacy_ticket))
      expect(stored_legacy.session_ref_sha256).to be_nil

      fence_time = stored_legacy.created_at + 1.second
      EmployeeW4AssistedSession.create!(
        company: company,
        employee: employee,
        form_kind: "w4",
        form_year: 2026,
        assisted_by_user: facilitator,
        assisted_by_role: "cornerstone_staff",
        launch_grant_digest: Digest::SHA256.hexdigest("grant_legacy_fence_1"),
        launch_grant_expires_at: fence_time + 2.minutes,
        redemption_attempted_at: fence_time,
        assisted_id_type: "guam_driver_license",
        assisted_id_attested_at: fence_time,
        manager_step_up_at: fence_time,
        manager_auth_level: "second_factor",
        manager_session_ref_sha256: Digest::SHA256.hexdigest("sess_legacy_fence_1"),
        device_ip_address: "127.0.0.1",
        device_user_agent: "RSpec",
        status: "pending_handoff",
        started_at: fence_time,
        expires_at: fence_time + 30.minutes,
        visited_steps: {}
      )

      expect(described_class.consume(legacy_ticket)).to be_nil
      expect(stored_legacy.reload.used_at).to be_present

      # Unfenced users with digest-less tickets continue to work normally.
      expect(described_class.consume(unfenced_ticket)).to include(
        "user_id" => other_user.id,
        "company_id" => company.id
      )
    end
  end
end
