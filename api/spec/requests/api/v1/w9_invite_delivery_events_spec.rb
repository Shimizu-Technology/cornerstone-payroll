# frozen_string_literal: true

require "rails_helper"

RSpec.describe "W-9 invite email delivery status and bounce handling", type: :request do
  include W9SpecHelpers
  include EmployeeLinkHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: organization, clerk_id: "clerk_w9_dlv_admin") }
  let(:client_manager) do
    create(:user, :with_client_assignment, role: :client, client_access_level: "manager",
      company: company, organization: organization, clerk_id: "clerk_w9_dlv_mgr")
  end
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      first_name: "Casey", last_name: "Synthetic", email: "contractor.one@example.test",
      ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
  end

  let(:secret_key) { SecureRandom.random_bytes(24) }
  let(:secret) { "whsec_#{Base64.strict_encode64(secret_key)}" }

  before do
    stub_w9_fingerprint_key!
    TenantScope.with_company(company.id) { enable_w9_digital!(company, admin) }
    create_approved_w9_ceremony!
  end

  around do |example|
    previous = ENV["RESEND_WEBHOOK_SECRET"]
    ENV["RESEND_WEBHOOK_SECRET"] = secret
    example.run
  ensure
    ENV["RESEND_WEBHOOK_SECRET"] = previous
  end

  def auth_headers(user, for_company: company)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true).merge("X-Company-Id" => for_company.id.to_s)
  end

  def resend_payload(type, email_id:, created_at:, bounce: nil)
    {
      type: type,
      created_at: created_at,
      data: {
        email_id: email_id,
        from: "Cornerstone Payroll <notices@cornerstone.example>",
        to: [ "contractor.one@example.test" ],
        subject: "Form W-9 requested",
        bounce: bounce
      }.compact
    }
  end

  def deliver_event(type, email_id: "re_w9_1", bounce: nil, timestamp: Time.current.to_i, key: secret_key,
    id: "msg_#{SecureRandom.hex(6)}", created_at: Time.current.utc.iso8601)
    body = resend_payload(type, email_id: email_id, created_at: created_at, bounce: bounce).to_json
    signature = Base64.strict_encode64(OpenSSL::HMAC.digest("SHA256", key, "#{id}.#{timestamp}.#{body}"))
    post "/api/v1/integrations/email_events", params: body,
      headers: {
        "CONTENT_TYPE" => "application/json",
        "svix-id" => id,
        "svix-timestamp" => timestamp.to_s,
        "svix-signature" => "v1,#{signature}"
      }
  end

  def send_w9_invite!(message_id: "re_w9_1", transport_response: nil, actor: admin, target_contractor: contractor, target_company: company)
    allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
    allow(PortalNotifications::Transport).to receive(:deliver).and_return(transport_response || { "id" => message_id })

    TenantScope.with_company(target_company.id) do
      W9InviteService.create!(
        company: target_company,
        employee: target_contractor,
        actor: actor,
        recipient_email: target_contractor.email,
        email_binding_confirmed: true
      )
    end
  end

  def reload_invite(invite)
    TenantScope.as_system(reason: "Spec reloads W-9 invite") { invite.reload }
  end

  describe "capturing provider message IDs on W-9 invite delivery" do
    it "records provider_message_id and sent status for live Resend deliveries" do
      result = send_w9_invite!(message_id: "re_w9_live_1")
      invite = reload_invite(result.invite)

      expect(result.delivery_status).to eq(:sent)
      expect(invite).to have_attributes(
        provider_message_id: "re_w9_live_1",
        delivery_status: "sent"
      )
      expect(invite.delivery_status_at).to be_present
    end

    it "records captured without a provider_message_id in capture mode" do
      result = send_w9_invite!(transport_response: { "id" => "captured-abc123", "captured" => true })
      invite = reload_invite(result.invite)

      expect(result.delivery_status).to eq(:captured)
      expect(invite).to have_attributes(provider_message_id: nil, delivery_status: "captured")
    end

    it "records skipped when email delivery is disabled" do
      allow(PortalNotifications).to receive(:delivery_enabled?).and_return(false)
      result = TenantScope.with_company(company.id) do
        W9InviteService.create!(
          company: company, employee: contractor, actor: admin,
          recipient_email: contractor.email, email_binding_confirmed: true
        )
      end

      expect(result.delivery_status).to eq(:skipped)
      expect(reload_invite(result.invite)).to have_attributes(provider_message_id: nil, delivery_status: "skipped")
    end

    it "records failed when transport raises an error" do
      allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
      allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
      allow(PortalNotifications::Transport).to receive(:deliver).and_raise(RuntimeError, "provider unavailable")

      result = TenantScope.with_company(company.id) do
        W9InviteService.create!(
          company: company, employee: contractor, actor: admin,
          recipient_email: contractor.email, email_binding_confirmed: true
        )
      end

      expect(result.delivery_status).to eq(:failed)
      expect(reload_invite(result.invite)).to have_attributes(provider_message_id: nil, delivery_status: "failed")
    end
  end

  describe "POST /api/v1/integrations/email_events for W-9 invites" do
    it "records delayed then delivered, ignores a later delayed, and tolerates send-to-webhook clock skew" do
      invite = send_w9_invite!(message_id: "re_w9_flow").invite
      skewed_time = (invite.delivery_status_at - 2.seconds).utc.iso8601

      deliver_event("email.delivery_delayed", email_id: "re_w9_flow", created_at: skewed_time)
      expect(response).to have_http_status(:no_content)
      expect(reload_invite(invite)).to have_attributes(delivery_status: "delayed")

      delivered_at = Time.zone.parse(skewed_time) + 5.seconds
      deliver_event("email.delivered", email_id: "re_w9_flow", created_at: delivered_at.utc.iso8601)
      expect(response).to have_http_status(:no_content)
      expect(reload_invite(invite)).to have_attributes(delivery_status: "delivered", delivery_status_at: delivered_at)

      deliver_event("email.delivery_delayed", email_id: "re_w9_flow", created_at: (delivered_at + 10.seconds).utc.iso8601)
      expect(response).to have_http_status(:no_content)
      expect(reload_invite(invite).delivery_status).to eq("delivered")
    end

    it "records bounced with bounce_type, keeps it over later delivered, and audits without email" do
      invite = send_w9_invite!(message_id: "re_w9_bounce").invite
      event_time = Time.current.utc.change(usec: 0)

      deliver_event("email.bounced", email_id: "re_w9_bounce",
        bounce: { type: "Permanent", subType: "General", message: "Mailbox does not exist" },
        created_at: event_time.iso8601)
      expect(response).to have_http_status(:no_content)
      expect(reload_invite(invite)).to have_attributes(
        delivery_status: "bounced",
        bounce_type: "Permanent",
        delivery_status_at: event_time
      )

      deliver_event("email.delivered", email_id: "re_w9_bounce", created_at: (event_time + 1.minute).iso8601)
      expect(response).to have_http_status(:no_content)
      expect(reload_invite(invite).delivery_status).to eq("bounced")

      audit = TenantScope.as_system(reason: "Spec reads W-9 bounce audit") do
        AuditLog.where(action: "employee_w9#invite_bounced", record_id: invite.id).sole
      end
      expect(audit).to have_attributes(company_id: company.id, record_type: "EmployeeW9Invite", event_category: "compliance")
      expect(audit.metadata).to include("employee_id" => contractor.id, "bounce_type" => "Permanent")
      expect(audit.to_json).not_to include(contractor.email)
    end

    it "records email.suppressed as bounced (blocking) and email.failed as failed (non-blocking)" do
      suppressed_worker = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
        email: "worker-suppressed@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
      suppressed_invite = send_w9_invite!(message_id: "re_w9_suppressed", target_contractor: suppressed_worker).invite

      deliver_event("email.suppressed", email_id: "re_w9_suppressed")
      expect(response).to have_http_status(:no_content)
      expect(reload_invite(suppressed_invite)).to have_attributes(delivery_status: "bounced", delivery_blocked?: true)

      failed_worker = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
        email: "worker-failed@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN_NEW, w9_on_file: false)
      failed_invite = send_w9_invite!(message_id: "re_w9_failed", target_contractor: failed_worker).invite

      deliver_event("email.failed", email_id: "re_w9_failed")
      expect(response).to have_http_status(:no_content)
      expect(reload_invite(failed_invite)).to have_attributes(delivery_status: "failed", delivery_blocked?: false)

      # Resending after a Resend-side email.failed event is allowed.
      allow(PortalNotifications::Transport).to receive(:deliver).and_return({ "id" => "re_w9_after_failed" })
      post "/api/v1/admin/employees/#{failed_worker.id}/w9/invites",
        params: { recipient_email: failed_worker.email, email_binding_confirmed: true },
        headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:created)
    end

    it "shows a transient bounce without permanently blocking resends and lets a newer provider event supersede it" do
      invite = send_w9_invite!(message_id: "re_w9_transient").invite
      first_at = Time.current.utc.change(usec: 0)

      deliver_event("email.bounced", email_id: "re_w9_transient",
        bounce: { type: "Transient", subType: "MailboxFull" }, created_at: first_at.iso8601)
      expect(response).to have_http_status(:no_content)
      expect(reload_invite(invite)).to have_attributes(
        delivery_status: "bounced",
        bounce_type: "Transient",
        delivery_blocked?: false
      )

      get "/api/v1/admin/employees/#{contractor.id}/w9", headers: auth_headers(admin)
      expect(response.parsed_body.fetch("data")).to include("delivery_blocked" => false, "can_invite" => true)
      expect(response.parsed_body.dig("data", "invites", 0, "blocks_current_email")).to be(false)

      # A newer delivery event after a transient bounce updates the status cleanly.
      deliver_event("email.delivered", email_id: "re_w9_transient", created_at: (first_at + 1.minute).iso8601)
      expect(response).to have_http_status(:no_content)
      expect(reload_invite(invite).delivery_status).to eq("delivered")

      # Resending after a transient bounce is allowed.
      allow(PortalNotifications::Transport).to receive(:deliver).and_return({ "id" => "re_w9_after_transient" })
      post "/api/v1/admin/employees/#{contractor.id}/w9/invites",
        params: { recipient_email: contractor.email, email_binding_confirmed: true },
        headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:created)
    end

    it "records complained, keeps it final, and audits without email" do
      invite = send_w9_invite!(message_id: "re_w9_spam").invite
      event_time = Time.current.utc.change(usec: 0)

      deliver_event("email.complained", email_id: "re_w9_spam", created_at: event_time.iso8601)
      expect(response).to have_http_status(:no_content)
      expect(reload_invite(invite)).to have_attributes(delivery_status: "complained", delivery_status_at: event_time)

      deliver_event("email.delivered", email_id: "re_w9_spam", created_at: (event_time + 1.minute).iso8601)
      expect(reload_invite(invite).delivery_status).to eq("complained")

      audit = TenantScope.as_system(reason: "Spec reads W-9 complaint audit") do
        AuditLog.where(action: "employee_w9#invite_complained", record_id: invite.id).sole
      end
      expect(audit).to have_attributes(company_id: company.id, record_type: "EmployeeW9Invite", event_category: "compliance")
      expect(audit.to_json).not_to include(contractor.email)
    end

    it "handles unknown event types and duplicate events idempotently" do
      invite = send_w9_invite!(message_id: "re_w9_idem").invite

      deliver_event("email.opened", email_id: "re_w9_idem", id: "msg_unknown_1")
      expect(response).to have_http_status(:no_content)
      expect(reload_invite(invite).delivery_status).to eq("sent")

      deliver_event("email.delivered", email_id: "re_unrelated_other", id: "msg_unmatched_1")
      expect(response).to have_http_status(:no_content)
      expect(reload_invite(invite).delivery_status).to eq("sent")

      2.times do
        deliver_event("email.bounced", email_id: "re_w9_idem", bounce: { type: "Permanent" }, id: "msg_dup_bounce")
        expect(response).to have_http_status(:no_content)
      end

      expect(EmailProviderEvent.where(event_id: "msg_dup_bounce").count).to eq(1)
      expect(reload_invite(invite).delivery_status).to eq("bounced")
      expect(TenantScope.as_system(reason: "Spec reads audits") do
        AuditLog.where(action: "employee_w9#invite_bounced", record_id: invite.id).count
      end).to eq(1)
    end

    it "refuses a bad signature, stale timestamp, missing headers, or missing secret" do
      invite = send_w9_invite!(message_id: "re_w9_sig").invite

      deliver_event("email.bounced", email_id: "re_w9_sig", key: SecureRandom.random_bytes(24))
      expect(response).to have_http_status(:unauthorized)

      deliver_event("email.bounced", email_id: "re_w9_sig", timestamp: 10.minutes.ago.to_i)
      expect(response).to have_http_status(:unauthorized)

      post "/api/v1/integrations/email_events", params: "{}", headers: { "CONTENT_TYPE" => "application/json" }
      expect(response).to have_http_status(:unauthorized)

      expect(reload_invite(invite).delivery_status).to eq("sent")

      ENV["RESEND_WEBHOOK_SECRET"] = nil
      deliver_event("email.bounced", email_id: "re_w9_sig")
      expect(response).to have_http_status(:not_found)
      expect(reload_invite(invite).delivery_status).to eq("sent")
    end

    it "reconciles a fast bounce arriving before provider_message_id is saved on send and via sweep" do
      # Case 1: Webhook arrives before deliver_invite commits provider_message_id.
      deliver_event("email.bounced", email_id: "re_w9_fast_send", bounce: { type: "Permanent" }, id: "msg_fast_w9_1")
      expect(response).to have_http_status(:no_content)
      expect(EmailProviderEvent.find_by!(event_id: "msg_fast_w9_1").applied_at).to be_nil

      result = send_w9_invite!(message_id: "re_w9_fast_send")
      expect(result.delivery_status).to eq(:bounced)
      expect(reload_invite(result.invite)).to have_attributes(delivery_status: "bounced", bounce_type: "Permanent")
      expect(EmailProviderEvent.find_by!(event_id: "msg_fast_w9_1").applied_at).to be_present

      # Case 2: Reconciled later by the periodic sweep.
      worker2 = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
        email: "contractor.two@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN_NEW, w9_on_file: false)
      invite2 = send_w9_invite!(message_id: nil, transport_response: { "id" => "captured-1", "captured" => true },
        target_contractor: worker2).invite
      deliver_event("email.delivered", email_id: "re_w9_sweep_2", id: "msg_sweep_w9_2")
      expect(response).to have_http_status(:no_content)
      expect(EmailProviderEvent.find_by!(event_id: "msg_sweep_w9_2").applied_at).to be_nil

      TenantScope.as_system(reason: "Spec simulates late provider id commit") do
        invite2.update_columns(provider_message_id: "re_w9_sweep_2", delivery_status: "sent")
      end

      DispatchEmployeeTaxFormNoticesJob.perform_now
      expect(reload_invite(invite2).delivery_status).to eq("delivered")
      expect(EmailProviderEvent.find_by!(event_id: "msg_sweep_w9_2").applied_at).to be_present
    end
  end

  describe "bounce and spam complaint send blocking and status exposure" do
    it "shows delivery status to staff and client managers, stops sends after bounce, and allows sending once email changes" do
      result = send_w9_invite!(message_id: "re_w9_block_1", actor: client_manager)
      invite = result.invite
      raw_token = result.raw_token

      deliver_event("email.bounced", email_id: "re_w9_block_1", bounce: { type: "Permanent" })
      expect(response).to have_http_status(:no_content)

      # Both staff and client manager endpoints report delivery_status and delivery_blocked.
      [
        [ "/api/v1/admin/employees/#{contractor.id}/w9", admin ],
        [ "/api/v1/client/employees/#{contractor.id}/w9", client_manager ]
      ].each do |path, user|
        get path, headers: auth_headers(user)
        expect(response).to have_http_status(:ok)
        data = response.parsed_body.fetch("data")
        expect(data).to include(
          "delivery_blocked" => true,
          "delivery_blocked_status" => "bounced",
          "can_invite" => false
        )
        expect(data.fetch("invites").first).to include(
          "id" => invite.id,
          "delivery_status" => "bounced",
          "bounce_type" => "Permanent",
          "blocks_current_email" => true
        )
        expect(data.fetch("invites").first["delivery_status_at"]).to be_present
      end

      # Further W-9 invite sends to the same address are refused for both staff and client managers.
      post_bounce_sends = 0
      allow(PortalNotifications::Transport).to receive(:deliver) { post_bounce_sends += 1; { "id" => "unexpected" } }
      [
        [ "/api/v1/admin/employees/#{contractor.id}/w9/invites", admin ],
        [ "/api/v1/client/employees/#{contractor.id}/w9/invites", client_manager ]
      ].each do |path, user|
        post path,
          params: { recipient_email: contractor.email, email_binding_confirmed: true },
          headers: auth_headers(user), as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["code"]).to eq("recipient_delivery_blocked")
        expect(response.parsed_body["error"]).to match(/bounced/i)
      end

      # OTP send to the bounced invite address is also refused.
      post "/api/v1/public/w9_invites/exchange", params: { token: raw_token }, as: :json
      expect(response).to have_http_status(:ok)
      post "/api/v1/public/w9_invites/send_otp",
        headers: { "X-W9-Link-Session" => response.parsed_body.dig("data", "link_session") }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("invite_delivery_blocked")

      # Direct mailer call refuses to send to the bounced address as defense in depth.
      expect(TenantScope.with_company(company.id) do
        W9Notifications::InviteEmail.deliver_invite(invite: invite.reload, token: raw_token)
      end).to eq(:skipped)
      expect(post_bounce_sends).to eq(0)

      # A case-only or whitespace-only email update does NOT lift the bounce block.
      TenantScope.with_company(company.id) do
        contractor.update!(email: "  CONTRACTOR.ONE@EXAMPLE.TEST  ")
      end
      post "/api/v1/admin/employees/#{contractor.id}/w9/invites",
        params: { recipient_email: "CONTRACTOR.ONE@EXAMPLE.TEST", email_binding_confirmed: true },
        headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("recipient_delivery_blocked")

      # Changing the contractor's email lifts the block for the new address.
      TenantScope.with_company(company.id) do
        contractor.update!(email: "contractor.updated@example.test")
      end

      get "/api/v1/client/employees/#{contractor.id}/w9", headers: auth_headers(client_manager)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data")).to include(
        "delivery_blocked" => false,
        "delivery_blocked_status" => nil,
        "can_invite" => true
      )
      expect(response.parsed_body.dig("data", "invites", 0, "blocks_current_email")).to be(false)

      allow(PortalNotifications::Transport).to receive(:deliver).and_return({ "id" => "re_w9_after_change" })
      post "/api/v1/client/employees/#{contractor.id}/w9/invites",
        params: { recipient_email: "contractor.updated@example.test", email_binding_confirmed: true },
        headers: auth_headers(client_manager), as: :json
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("data", "delivery_status")).to eq("sent")

      deliver_event("email.delivered", email_id: "re_w9_after_change")
      expect(response).to have_http_status(:no_content)

      get "/api/v1/admin/employees/#{contractor.id}/w9", headers: auth_headers(admin)
      expect(response.parsed_body.dig("data", "invites", 0, "delivery_status")).to eq("delivered")
      expect(response.parsed_body.dig("data", "invites", 1, "delivery_status")).to eq("bounced")
    end

    it "stops further sends after a spam complaint until email changes, while allowing resends after delayed delivery" do
      invite = send_w9_invite!(message_id: "re_w9_delay_then_spam").invite

      deliver_event("email.delivery_delayed", email_id: "re_w9_delay_then_spam")
      expect(response).to have_http_status(:no_content)

      # Delayed delivery does not block resending.
      allow(PortalNotifications::Transport).to receive(:deliver).and_return({ "id" => "re_w9_resent_after_delay" })
      post "/api/v1/admin/employees/#{contractor.id}/w9/invites",
        params: { recipient_email: contractor.email, email_binding_confirmed: true },
        headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:created)

      deliver_event("email.complained", email_id: "re_w9_resent_after_delay")
      expect(response).to have_http_status(:no_content)

      post "/api/v1/admin/employees/#{contractor.id}/w9/invites",
        params: { recipient_email: contractor.email, email_binding_confirmed: true },
        headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["code"]).to eq("recipient_delivery_blocked")
      expect(response.parsed_body["error"]).to match(/spam/i)
      expect(reload_invite(invite).status).to eq("revoked")
    end

    it "keeps bounce blocks isolated per company" do
      send_w9_invite!(message_id: "re_w9_co_a")
      deliver_event("email.bounced", email_id: "re_w9_co_a", bounce: { type: "Permanent" })
      expect(response).to have_http_status(:no_content)

      other_company = create(:company)
      other_admin = create(:user, role: :org_admin, company: other_company, organization: other_company.organization, clerk_id: "clerk_w9_other_admin")
      other_contractor = create(:employee, company: other_company, employment_type: "contractor", contractor_type: "individual",
        email: contractor.email, ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN_NEW, w9_on_file: false)
      TenantScope.with_company(other_company.id) { enable_w9_digital!(other_company, other_admin) }

      allow(PortalNotifications).to receive(:delivery_enabled?).and_return(true)
      allow(PortalNotifications::Transport).to receive(:configured?).and_return(true)
      allow(PortalNotifications::Transport).to receive(:deliver).and_return({ "id" => "re_w9_co_b" })

      post "/api/v1/admin/employees/#{other_contractor.id}/w9/invites",
        params: { recipient_email: other_contractor.email, email_binding_confirmed: true },
        headers: auth_headers(other_admin, for_company: other_company), as: :json
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("data", "delivery_status")).to eq("sent")
    end
  end
end
