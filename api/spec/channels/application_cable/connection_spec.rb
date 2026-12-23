# frozen_string_literal: true

require "rails_helper"

RSpec.describe ApplicationCable::Connection, type: :channel do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:user) { create(:user, company: company, organization: organization, role: "admin") }

  before do
    allow_any_instance_of(described_class).to receive(:auth_disabled?).and_return(false)
  end

  def issue_ticket
    CableTicketService.issue!(user: user, company_id: company.id)
  end

  it "rejects a Website editor even with a previously issued ticket" do
    ticket = issue_ticket
    user.update!(role: :website_editor)
    expect { connect params: { ticket: ticket } }.to have_rejected_connection
  end

  it "connects an active user in an active organization" do
    connect params: { ticket: issue_ticket }

    expect(connection.current_user).to eq(user)
    expect(connection.current_company).to eq(company)
  end

  it "rejects an inactive user even when the ticket was issued before deactivation" do
    ticket = issue_ticket
    user.update_columns(active: false)

    expect { connect params: { ticket: ticket } }.to have_rejected_connection
  end

  it "rejects a regular user in an inactive organization" do
    ticket = issue_ticket
    organization.update_columns(status: "inactive")

    expect { connect params: { ticket: ticket } }.to have_rejected_connection
  end

  it "allows an active super admin to recover an inactive organization" do
    user.update!(role: "super_admin")
    ticket = issue_ticket
    organization.update_columns(status: "inactive")

    connect params: { ticket: ticket }

    expect(connection.current_user).to eq(user)
    expect(connection.current_company).to eq(company)
  end

  it "rejects an array-valued ticket without raising a digest error" do
    expect { connect params: { ticket: [ "invalid" ] } }.to have_rejected_connection
  end

  describe "MFA at connection time" do
    around do |example|
      previous = ENV["REQUIRE_MFA"]
      ENV["REQUIRE_MFA"] = "false"
      example.run
    ensure
      ENV["REQUIRE_MFA"] = previous
    end

    it "rejects a ticket issued before enforcement was enabled" do
      ticket = issue_ticket
      ENV["REQUIRE_MFA"] = "true"

      expect do
        connect params: { ticket: ticket }, headers: { "User-Agent" => "Cable connection spec" },
          env: { "REMOTE_ADDR" => "192.0.2.81" }
      end.to have_rejected_connection
      expect(AuditLog.last).to have_attributes(
        action: "authentication#mfa_required_denied", event_category: "security", metadata: { "source" => "action_cable" },
        subject_name: user.name, ip_address: "192.0.2.81", user_agent: "Cable connection spec"
      )
    end

    it "accepts a verified ticket once and retains the ticket's company scope" do
      ENV["REQUIRE_MFA"] = "true"
      ticket = CableTicketService.issue!(user: user, company_id: company.id, clerk_token_payload: { "fva" => [ 5, 0 ], "two_factor_enabled" => true })

      connect params: { ticket: ticket }

      expect(connection.current_user).to eq(user)
      expect(connection.current_company).to eq(company)
      expect { connect params: { ticket: ticket } }.to have_rejected_connection
    end
  end

  describe "assisted W-4 facilitator session fence" do
    let(:demo_company) { create(:company, organization: organization, demo: true) }
    let(:employee) { create(:employee, company: demo_company, ssn_encrypted: "900-43-4112") }

    def fence_session!(sid)
      now = Time.current
      EmployeeW4AssistedSession.create!(
        company: demo_company,
        employee: employee,
        form_kind: "w4",
        form_year: 2026,
        assisted_by_user: user,
        assisted_by_role: "cornerstone_staff",
        launch_grant_digest: Digest::SHA256.hexdigest("grant_conn_#{SecureRandom.hex(8)}"),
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
    end

    it "rejects an unused ticket issued before handoff once its Clerk session is fenced, and allows a fresh session" do
      pre_handoff_ticket = CableTicketService.issue!(
        user: user,
        company_id: company.id,
        clerk_token_payload: { "sid" => "sess_mgr_before_handoff" }
      )
      fence_session!("sess_mgr_before_handoff")

      expect { connect params: { ticket: pre_handoff_ticket } }.to have_rejected_connection

      fresh_ticket = CableTicketService.issue!(
        user: user,
        company_id: company.id,
        clerk_token_payload: { "sid" => "sess_mgr_after_signin" }
      )
      connect params: { ticket: fresh_ticket }

      expect(connection.current_user).to eq(user)
      expect(connection.current_company).to eq(company)
      expect(connection.current_session_ref_sha256).to eq(Digest::SHA256.hexdigest("sess_mgr_after_signin"))
      expect(connection.connected_at).to be_present
    end

    it "rejects a legacy digest-less ticket issued before a facilitator fence and allows unfenced legacy tickets" do
      legacy_ticket = CableTicketService.issue!(user: user, company_id: company.id)
      other_user = create(:user, company: company, organization: organization, role: "admin")
      other_ticket = CableTicketService.issue!(user: other_user, company_id: company.id)

      fence_session!("sess_mgr_legacy_fence")

      expect { connect params: { ticket: legacy_ticket } }.to have_rejected_connection

      connect params: { ticket: other_ticket }
      expect(connection.current_user).to eq(other_user)
      expect(connection.current_session_ref_sha256).to be_nil
      expect(connection.connected_at).to be_present
    end
  end
end
