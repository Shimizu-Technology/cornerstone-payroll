# frozen_string_literal: true

require "rails_helper"

RSpec.describe "ClerkInvitationService#revoke_and_confirm_session" do
  let(:service) do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("CLERK_SECRET_KEY").and_return("sk_test_synthetic")
    ClerkInvitationService.new
  end

  def stub_responses(*responses)
    http = instance_double(Net::HTTP)
    allow(Net::HTTP).to receive(:new).and_return(http)
    allow(http).to receive(:use_ssl=)
    allow(http).to receive(:open_timeout=)
    allow(http).to receive(:read_timeout=)
    allow(http).to receive(:write_timeout=)
    allow(http).to receive(:request).and_return(*responses)
    http
  end

  def json_response(code, body)
    klass = code.to_i == 200 ? Net::HTTPOK : Net::HTTPInternalServerError
    response = klass.new("1.1", code.to_s, "")
    allow(response).to receive(:body).and_return(body.to_json)
    response
  end

  it "confirms revocation only when revoke succeeds and read-back shows terminal status and matching user/session" do
    stub_responses(
      json_response(200, { id: "sess_abc", user_id: "user_1", status: "revoked" }),
      json_response(200, { id: "sess_abc", user_id: "user_1", status: "revoked" })
    )

    result = service.revoke_and_confirm_session("sess_abc", expected_user_id: "user_1")
    expect(result).to eq({ confirmed: true, status: "revoked" })
  end

  it "fails closed when read-back still reports active status" do
    stub_responses(
      json_response(200, { id: "sess_abc", user_id: "user_1", status: "revoked" }),
      json_response(200, { id: "sess_abc", user_id: "user_1", status: "active" })
    )

    result = service.revoke_and_confirm_session("sess_abc", expected_user_id: "user_1")
    expect(result[:confirmed]).to be(false)
  end

  it "fails closed when read-back user_id does not match expected_user_id" do
    stub_responses(
      json_response(200, { id: "sess_abc", user_id: "user_other", status: "revoked" }),
      json_response(200, { id: "sess_abc", user_id: "user_other", status: "revoked" })
    )

    result = service.revoke_and_confirm_session("sess_abc", expected_user_id: "user_1")
    expect(result[:confirmed]).to be(false)
  end

  it "fails closed on Clerk API errors or missing secret key without clobbering existing thread target" do
    stub_responses(json_response(500, { errors: [ { message: "boom" } ] }))
    expect(service.revoke_and_confirm_session("sess_abc", expected_user_id: "user_1")[:confirmed]).to be(false)

    sentinel = { session_id: "sess_existing", clerk_user_id: "user_existing" }
    Thread.current[:staging_clerk_session_target] = sentinel
    expect(service.revoke_and_confirm_session("not-a-session", expected_user_id: "user_1")[:confirmed]).to be(false)
    expect(Thread.current[:staging_clerk_session_target]).to eq(sentinel)

    allow(ENV).to receive(:[]).with("CLERK_SECRET_KEY").and_return(nil)
    unconfigured = ClerkInvitationService.new
    expect(unconfigured.revoke_and_confirm_session("sess_abc", expected_user_id: "user_1")[:confirmed]).to be(false)
    expect(Thread.current[:staging_clerk_session_target]).to eq(sentinel)
  ensure
    Thread.current[:staging_clerk_session_target] = nil
  end

  describe "staging outbound policy integration" do
    let(:staging_env) do
      {
        "DEPLOYMENT_ENV" => "staging",
        "STAGING_STORAGE_BUCKET" => "synthetic-staging-bucket",
        "PRODUCTION_STORAGE_BUCKET" => "synthetic-live-bucket",
        "AWS_S3_BUCKET" => "synthetic-staging-bucket",
        "AWS_ACCOUNT_ID" => "111122223333",
        "AWS_REGION" => "us-east-1",
        "STAGING_STORAGE_ACCOUNT_ID" => "111122223333",
        "PRODUCTION_STORAGE_ACCOUNT_ID" => "999988887777",
        "STAGING_STORAGE_ENDPOINT" => "https://s3.us-east-1.amazonaws.com",
        "PRODUCTION_STORAGE_ENDPOINT" => "https://s3.us-west-2.amazonaws.com",
        "STAGING_STORAGE_REGION" => "us-east-1",
        "AWS_ACCESS_KEY_ID" => "synthetic-staging-key",
        "AWS_SECRET_ACCESS_KEY" => "synthetic-only",
        "STAGING_STORAGE_ACCESS_KEY_SHA256" => Digest::SHA256.hexdigest("synthetic-staging-key"),
        "PRODUCTION_STORAGE_ACCESS_KEY_SHA256" => Digest::SHA256.hexdigest("synthetic-live-key"),
        "CLERK_SECRET_KEY" => "sk_test_staging_only",
        "CLERK_ISSUER" => "https://staging-clerk.example.test",
        "STAGING_CLERK_ISSUER" => "https://staging-clerk.example.test",
        "PRODUCTION_CLERK_ISSUER" => "https://prod-clerk.example.test",
        "STAGING_TESTER_BINDINGS" => [
          { "user_id" => 1, "email" => "tester@example.test", "clerk_subject" => "user_tester1" }
        ].to_json
      }
    end

    let(:clerk_http) do
      Struct.new(:address, :port, :use_ssl?).new("api.clerk.com", 443, true)
    end

    it "authorizes revoke and read-back for a bound staging tester session and clears thread state" do
      http = stub_responses(
        json_response(200, { id: "sess_stage_1", user_id: "user_tester1", status: "revoked" }),
        json_response(200, { id: "sess_stage_1", user_id: "user_tester1", status: "revoked" })
      )
      allow(http).to receive(:request) do |req|
        StagingOutboundPolicy.http_request!(clerk_http, req, env: staging_env)
        json_response(200, { id: "sess_stage_1", user_id: "user_tester1", status: "revoked" })
      end

      result = service.revoke_and_confirm_session("sess_stage_1", expected_user_id: "user_tester1")
      expect(result).to eq({ confirmed: true, status: "revoked" })
      expect(Thread.current[:staging_clerk_session_target]).to be_nil
    end

    it "blocks non-tester users, unbound sessions, and shared production credentials in staging" do
      revoke_req = Net::HTTP::Post.new("/v1/sessions/sess_stage_1/revoke")
      read_req = Net::HTTP::Get.new("/v1/sessions/sess_stage_1")

      # Unbound thread target is blocked for both revoke and read-back.
      expect do
        StagingOutboundPolicy.http_request!(clerk_http, revoke_req, env: staging_env)
      end.to raise_error(StagingOutboundPolicy::Blocked, /explicitly bound tester session/)
      expect do
        StagingOutboundPolicy.http_request!(clerk_http, read_req, env: staging_env)
      end.to raise_error(StagingOutboundPolicy::Blocked, /explicitly bound tester session/)

      # Non-tester clerk_user_id is blocked even with a bound target.
      Thread.current[:staging_clerk_session_target] = { session_id: "sess_stage_1", clerk_user_id: "user_not_tester" }
      expect do
        StagingOutboundPolicy.http_request!(clerk_http, revoke_req, env: staging_env)
      end.to raise_error(StagingOutboundPolicy::Blocked, /not a named tester/)

      # Mismatched session_id is blocked.
      Thread.current[:staging_clerk_session_target] = { session_id: "sess_other", clerk_user_id: "user_tester1" }
      expect do
        StagingOutboundPolicy.http_request!(clerk_http, revoke_req, env: staging_env)
      end.to raise_error(StagingOutboundPolicy::Blocked, /explicitly bound tester session/)

      # Shared production credentials remain blocked even for a bound tester session.
      Thread.current[:staging_clerk_session_target] = { session_id: "sess_stage_1", clerk_user_id: "user_tester1" }
      shared_env = staging_env.merge(
        "STAGING_SHARES_PRODUCTION_CLERK" => "true",
        "STAGING_SHARES_PRODUCTION_STORAGE" => "true",
        "STAGING_STORAGE_WRITE_PREFIX" => "staging/2026-12-03/",
        "CLERK_ISSUER" => "https://prod-clerk.example.test",
        "STAGING_CLERK_ISSUER" => "https://prod-clerk.example.test"
      )
      expect do
        StagingOutboundPolicy.http_request!(clerk_http, revoke_req, env: shared_env)
      end.to raise_error(StagingOutboundPolicy::Blocked, /shared production credentials/)
    ensure
      Thread.current[:staging_clerk_session_target] = nil
    end
  end
end
