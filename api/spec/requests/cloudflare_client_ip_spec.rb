# frozen_string_literal: true

require "rails_helper"

# Hosted shape: client -> Cloudflare edge -> Render proxy (private peer) -> Puma.
RSpec.describe "Client IP behind Render and Cloudflare", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:render_proxy) { { "REMOTE_ADDR" => "10.209.25.240" } }
  let(:edge) { "172.70.1.2" }
  let(:client) { "198.51.100.25" }
  let(:other_client) { "198.51.100.26" }

  def via_cloudflare(ip, forged_prefix: nil)
    { "X-Forwarded-For" => [ forged_prefix, ip, edge ].compact.join(", "), "CF-Connecting-IP" => ip }
  end

  it "gives the request, audit context, throttle and request log the client, not the edge" do
    output = StringIO.new
    allow(Rails).to receive(:logger).and_return(ActiveSupport::TaggedLogging.new(Logger.new(output)))
    expect(Current).to receive(:ip_address=).with(client).at_least(:once).and_call_original

    get "/api/v1/auth/me", headers: via_cloudflare(client, forged_prefix: "203.0.113.9"), env: render_proxy

    expect(response).to have_http_status(:unauthorized)
    expect(request.remote_ip).to eq(client)
    expect(Rack::Attack.throttle_ip(Rack::Attack::Request.new(request.env))).to eq(client)
    expect(output.string).to include("Started GET \"/api/v1/auth/me\" for #{client}")
  end

  it "keeps the edge when the user's own headers are the only claim" do
    get "/api/v1/auth/me",
        headers: { "X-Forwarded-For" => "203.0.113.9, #{edge}", "CF-Connecting-IP" => client, "True-Client-IP" => client },
        env: render_proxy

    expect(request.remote_ip).to eq(edge)
    expect(Rack::Attack.throttle_ip(Rack::Attack::Request.new(request.env))).to eq(edge)
  end

  it "records the client IP on audit logs" do
    organization = create(:organization)
    company = create(:company, organization: organization)
    employee = create(:employee, company: company)
    accountant = create(:user, company: company, organization: organization, role: :accountant)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(accountant)

    expect {
      post "/api/v1/admin/employees/#{employee.id}/notes",
           params: { note: { body: "Synthetic note" } }.to_json,
           headers: via_cloudflare("2001:db8::25").merge("X-Company-Id" => company.id.to_s, "Content-Type" => "application/json"),
           env: render_proxy
    }.to change(AuditLog, :count).by(1)

    expect(response).to have_http_status(:created)
    expect(AuditLog.order(:id).last.ip_address.to_s).to eq("2001:db8::25")
  end

  describe "rate limits" do
    around do |example|
      previously_enabled = Rack::Attack.enabled
      Rack::Attack.enabled = true
      Rack::Attack.cache.store.clear if Rack::Attack.cache.store.respond_to?(:clear)
      example.run
    ensure
      Rack::Attack.cache.store.clear if Rack::Attack.cache.store.respond_to?(:clear)
      Rack::Attack.enabled = previously_enabled
    end

    it "puts two people behind the same Cloudflare edge in separate intake buckets" do
      limit = Rack::Attack.throttles.fetch("tax_intake/submissions_ip").limit
      intake = "/api/v1/public/tax_intake/submissions"

      freeze_time do
        limit.times do
          post intake, headers: via_cloudflare(client), env: render_proxy
          expect(response).not_to have_http_status(:too_many_requests)
        end
        post intake, headers: via_cloudflare(client), env: render_proxy
        expect(response).to have_http_status(:too_many_requests)

        post intake, headers: via_cloudflare(other_client), env: render_proxy
        expect(response).not_to have_http_status(:too_many_requests)

        # Rotating a forged prefix does not give the first person a new bucket.
        post intake, headers: via_cloudflare(client, forged_prefix: "203.0.113.77"), env: render_proxy
        expect(response).to have_http_status(:too_many_requests)
      end
    end
  end
end
