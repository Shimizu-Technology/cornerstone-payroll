# frozen_string_literal: true

require "rails_helper"

# The emailed W-9 link (#1420): token -> link session -> emailed code -> session.
RSpec.describe "Public W-9 link", type: :request do
  include W9SpecHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Synthetic Requester") }
  let(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization) }
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      first_name: "Jordan", last_name: "Synthetic", email: "jordan@example.test", address_line1: "1 Stored Rd",
      city: "Tamuning", state: "GU", zip: "96913", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
  end
  let(:codes) { [] }
  let!(:ceremony) { create_approved_w9_ceremony! }
  let!(:created) do
    stub_w9_fingerprint_key!
    in_company do
      enable_w9_digital!(company, admin)
      W9InviteService.create!(company: company, employee: contractor, actor: admin,
        recipient_email: contractor.email, email_binding_confirmed: true)
    end
  end
  let(:token) { created.raw_token }
  let(:invite) { created.invite }

  before do
    allow(W9Notifications::InviteEmail).to receive(:deliver_otp) { |code:, **| codes << code; :captured }
  end

  def in_company(&) = TenantScope.with_company(company.id, &)

  def public_post(action, headers: {}, **params)
    post "/api/v1/public/w9_invites/#{action}", params: params, headers: headers, as: :json
    response
  end

  def open_link(value = token)
    public_post(:exchange, token: value)
    { "X-W9-Link-Session" => response.parsed_body.dig("data", "link_session").to_s }
  end

  def verify(link)
    public_post(:send_otp, headers: link)
    public_post(:verify_otp, headers: link, code: codes.last)
    { "X-W9-Session-Token" => response.parsed_body.dig("data", "session_token").to_s }
  end

  def expect_unavailable
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).to eq("error" => W9InviteService::LINK_UNAVAILABLE, "code" => "link_unavailable")
  end

  it "opens without sending a code or saying anything about the request" do
    link = open_link

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["data"].keys).to contain_exactly("state", "link_session")
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(codes).to be_empty

    public_post(:send_otp, headers: link)
    expect(response.parsed_body).to eq("data" => { "state" => "code_sent" })
    expect(codes.size).to eq(1)

    public_post(:verify_otp, headers: link, code: codes.last == "000000" ? "000001" : "000000")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.body).not_to match(/Synthetic Requester|jordan|attempts/i)

    public_post(:verify_otp, headers: link, code: codes.last)
    expect(response.parsed_body.dig("data", "request", "company_name")).to eq("Synthetic Requester")
    expect(response.parsed_body.dig("data", "prefill")).to eq("line1_name" => "Jordan Synthetic")
    expect(response.body).not_to include("1 Stored Rd")
    expect(in_company { invite.reload }).to have_attributes(exchange_session_digest: nil, exchange_session_expires_at: nil)
  end

  it "does not prefill a stored business name" do
    in_company { contractor.update!(contractor_type: "business", business_name: "Stored Studio LLC", contractor_ein: W9SpecHelpers::SYNTHETIC_EIN) }
    verify(open_link)
    expect(response.parsed_body.dig("data", "prefill")).to eq("line1_name" => nil)
    expect(response.body).not_to include("Stored Studio")
  end

  it "has no GET and takes the token only from the exchange body" do
    get "/api/v1/public/w9_invites", headers: { "X-W9-Invite-Token" => token }
    expect(response).to have_http_status(:not_found)
    post "/api/v1/public/w9_invites/exchange?token=#{token}", as: :json
    expect_unavailable
    public_post(:exchange, headers: { "X-W9-Invite-Token" => token, "X-W9-Link-Session" => token })
    expect_unavailable
    expect(in_company { invite.reload.exchange_session_digest }).to be_nil
  end

  it "keeps each credential to its own step" do
    link = open_link
    raw_session = link.fetch("X-W9-Link-Session")

    %i[send_otp verify_otp not_meant_for_me].each do |action|
      public_post(action, headers: { "X-W9-Link-Session" => token }, code: "123456")
      expect_unavailable
    end
    public_post(:exchange, token: raw_session)
    expect_unavailable
    %i[step preview sign].each do |action|
      [ token, raw_session ].each do |value|
        public_post(action, headers: { "X-W9-Session-Token" => value }, step: "tin", w9: synthetic_w9_entries)
        expect_unavailable
      end
    end

    session = verify(link)
    %i[send_otp verify_otp not_meant_for_me].each do |action|
      public_post(action, headers: link, code: codes.last)
      expect_unavailable
    end
    public_post(:step, headers: session, step: "tin")
    expect(response).to have_http_status(:ok)
  end

  it "replaces the earlier link session when the link opens again" do
    first = open_link
    second = open_link
    public_post(:send_otp, headers: first)
    expect_unavailable
    public_post(:send_otp, headers: second)
    expect(response).to have_http_status(:ok)
  end

  it "ends a link session after 30 minutes" do
    link = open_link
    travel W9Digital::EXCHANGE_LIFETIME + 1.second do
      public_post(:send_otp, headers: link)
      expect_unavailable
      expect(open_link.values.first).to be_present
    end
  end

  it "lets a lapsed verified session verify again" do
    session = verify(open_link)
    travel W9Digital::SESSION_LIFETIME + 1.second do
      public_post(:step, headers: session, step: "tin")
      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body["code"]).to eq("otp_verification_required")
      renewed = verify(open_link)
      public_post(:step, headers: renewed, step: "tin")
      expect(response).to have_http_status(:ok)
      public_post(:step, headers: session, step: "tin")
      expect_unavailable
    end
  end

  it "gives every unusable link the same answer at every step" do
    states = {
      "unknown" => -> { },
      "malformed" => -> { },
      "expired" => -> { invite.update!(expires_at: 1.second.ago) },
      "marked expired" => -> { invite.update!(status: "expired") },
      "revoked" => -> { invite.update!(status: "revoked", revoked_at: Time.current, revoke_reason: "cancelled") },
      "completed" => -> { invite.update!(status: "completed", completed_at: Time.current) },
      "locked" => -> { invite.update!(otp_attempts: W9Digital::OTP_MAX_ATTEMPTS) },
      "email changed" => -> { contractor.update_columns(email: "moved@example.test") },
      "reclassified" => -> { contractor.update_columns(employment_type: "hourly") },
      "terminated" => -> { contractor.update_columns(status: "terminated") },
      "switched off" => -> { ModuleSwitch.turn_off!(company, W9Digital::KEY, actor: admin, reason: "Synthetic",
        expected_id: CompanyModuleSwitch.where(company: company, key: W9Digital::KEY).last.id) },
      "link session lapsed" => -> { invite.update!(exchange_session_expires_at: 1.second.ago, otp_session_digest: nil) },
      "wording not approved" => -> { allow_any_instance_of(W9CeremonyVersion).to receive(:usable_for_company?).and_return(false) }
    }
    link = open_link
    session = "s" * 43
    in_company { invite.reload.update!(otp_session_digest: EmployeeW9Invite.digest_token(session), otp_verified_at: Time.current) }

    states.each do |name, change|
      ActiveRecord::Base.transaction(requires_new: true) do
        in_company(&change)
        value = { "unknown" => "u" * 43, "malformed" => "no" }.fetch(name, nil)
        link_headers = value ? { "X-W9-Link-Session" => value } : link
        session_headers = { "X-W9-Session-Token" => value || session }
        answers = [
          *(name == "link session lapsed" ? [] : [ public_post(:exchange, token: value || token) ]),
          *%i[send_otp verify_otp not_meant_for_me].map { |action| public_post(action, headers: link_headers, code: "123456") },
          # Input that would be refused on a live link gets no answer of its own.
          public_post(:verify_otp, headers: link_headers, code: "bad"),
          # A lock comes from wrong codes, which end the verified session first.
          *(name == "locked" ? [] : %i[step preview sign].map do |action|
            [ [ "tin", synthetic_w9_entries ], [ "bad", {} ] ].map do |step, entries|
              public_post(action, headers: session_headers, step: step, w9: entries, ceremony_version_id: ceremony.id,
                typed_name: "Jordan Synthetic", payload_sha256: "a" * 64, preview_token: "p")
            end
          end.flatten)
        ]
        expect(answers.map { |answer| [ answer.status, answer.body ] }.uniq).to eq(
          [ [ 404, { error: W9InviteService::LINK_UNAVAILABLE, code: "link_unavailable" }.to_json ] ]
        ), name
        raise ActiveRecord::Rollback
      end
      invite.reload
      contractor.reload
    end
    expect(codes).to be_empty
  end

  it "closes a link whose address changed without callbacks, and sends no code to the old one" do
    link = open_link
    in_company { Employee.where(id: contractor.id).update_all(email: "moved@example.test") }
    public_post(:send_otp, headers: link)
    expect_unavailable
    expect(codes).to be_empty
    expect(in_company { invite.reload }).to have_attributes(status: "revoked", revoke_reason: "email_changed",
      revoked_by_id: nil, exchange_session_digest: nil)
  end

  it "caps codes per link even when the link is opened again each time" do
    W9Digital::OTP_SENDS_PER_WINDOW.times do |index|
      travel_to(Time.current + (W9Digital::OTP_RESEND_COOLDOWN + 1.second) * (index.zero? ? 0 : 1))
      public_post(:send_otp, headers: open_link)
      expect(response).to have_http_status(:ok)
    end
    travel_to(Time.current + W9Digital::OTP_RESEND_COOLDOWN + 1.second)
    public_post(:send_otp, headers: open_link)
    expect(response).to have_http_status(:too_many_requests)
    expect(response.parsed_body["code"]).to eq("otp_resend_cooldown")
    expect(codes.size).to eq(W9Digital::OTP_SENDS_PER_WINDOW)

    travel_to(Time.current + W9Digital::OTP_SEND_WINDOW)
    public_post(:send_otp, headers: open_link)
    expect(response).to have_http_status(:ok)
  end

  it "counts wrong codes across link sessions, then closes the door with the uniform answer" do
    public_post(:send_otp, headers: open_link)
    wrong = codes.last == "000000" ? "000001" : "000000"
    (W9Digital::OTP_MAX_ATTEMPTS - 1).times do
      public_post(:verify_otp, headers: open_link, code: wrong)
      expect(response.parsed_body["code"]).to eq("otp_invalid")
    end
    link = open_link
    public_post(:verify_otp, headers: link, code: wrong)
    expect_unavailable
    public_post(:verify_otp, headers: link, code: codes.last)
    expect_unavailable
    public_post(:exchange, token: token)
    expect_unavailable
  end

  it "takes a code once" do
    link = open_link
    verify(link)
    public_post(:verify_otp, headers: open_link, code: codes.last)
    expect(response.parsed_body["code"]).to eq("otp_expired")
  end

  it "stops a misdirected link, tells the people who can fix the address, and reveals nothing" do
    link = open_link
    public_post(:send_otp, headers: link)
    expect { public_post(:not_meant_for_me, headers: link) }.to change(PortalNotificationEvent.where(event_type: "w9_link_reported"), :count).by(2)

    expect(response.parsed_body).to eq("data" => { "state" => "stopped" })
    stopped = in_company { invite.reload }
    expect(stopped).to have_attributes(status: "revoked", revoke_reason: "recipient_reported", revoked_by_id: nil, **W9Routes::CLEARED)
    expect(stopped.access_events.last["event"]).to eq("recipient_reported")
    event = PortalNotificationEvent.where(event_type: "w9_link_reported").first
    email = PortalNotifications::Email.new(audience: "staff", delivery_mode: "immediate", events: [ event ])
    expect(email.html).to include("/companies/#{company.id}/employees/#{contractor.id}\"", "wasn&#39;t meant for them")
    expect(AuditLog.where(action: "employee_w9#routes_closed").last.metadata).to include("reason" => "recipient_reported")
    public_post(:not_meant_for_me, headers: link)
    expect_unavailable
    public_post(:exchange, token: token)
    expect_unavailable
  end

  it "stays stopped when the alert can't be written" do
    link = open_link
    allow(PortalNotifications).to receive(:record!).and_raise(ActiveRecord::StatementInvalid, "synthetic")
    public_post(:not_meant_for_me, headers: link)
    expect(response).to have_http_status(:ok)
    expect(in_company { invite.reload.status }).to eq("revoked")
  end

  it "keeps the token, link session and code out of the logs" do
    output = StringIO.new
    capture = ActiveSupport::Logger.new(output).tap { |logger| logger.level = :debug }
    Rails.logger.broadcast_to(capture)
    begin
      link = open_link
      session = verify(link)
      public_post(:step, headers: session, step: "tin")
    ensure
      Rails.logger.stop_broadcasting_to(capture)
    end
    expect(output.string).to include("/api/v1/public/w9_invites/exchange")
    [ token, link.values.first, session.values.first, codes.last ].each { |secret| expect(output.string).not_to include(secret) }
    in_company do
      expect(invite.reload.inspect).not_to include(invite.token_digest)
      expect(invite.inspect).to include("exchange_session_digest: [FILTERED]").or include("exchange_session_digest: nil")
    end
  end
end
