# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

RSpec.describe EmployeeLinks::SubdomainReadiness do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:host_url) { "https://coral-ready.shimizu-technology.com/" }
  let(:app_html) { "<!doctype html><html><head><title>Employee app</title></head><body><div id=\"root\"></div></body></html>" }
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }

  before do
    allow(Rails).to receive(:cache).and_return(cache)
    allow(described_class).to receive(:probing?).and_return(true)
  end

  describe ".ready?" do
    it "is ready once the host serves the employee app over HTTPS, and remembers it" do
      stub = stub_request(:get, host_url).to_return(status: 200, body: app_html)

      expect(described_class.ready?("coral-ready")).to be(true)
      expect(described_class.ready?("coral-ready")).to be(true)
      expect(stub).to have_been_requested.once
    end

    it "isn't ready while DNS, TLS or the connection fails, and checks again after a few minutes" do
      stub_request(:get, host_url).to_raise(SocketError.new("getaddrinfo: nodename nor servname provided"))
      expect(described_class.ready?("coral-ready")).to be(false)

      # Within the window, the failure is remembered.
      stub_request(:get, host_url).to_return(status: 200, body: app_html)
      expect(described_class.ready?("coral-ready")).to be(false)

      travel(described_class::NOT_LIVE_TTL + 1.second) do
        expect(described_class.ready?("coral-ready")).to be(true)
      end
    end

    it "isn't ready for a timeout, a TLS error, a redirect, an error page or another site's page" do
      [
        -> { stub_request(:get, host_url).to_timeout },
        -> { stub_request(:get, host_url).to_raise(OpenSSL::SSL::SSLError) },
        -> { stub_request(:get, host_url).to_return(status: 301, headers: { "Location" => "https://www.shimizu-technology.com/" }) },
        -> { stub_request(:get, host_url).to_return(status: 404, body: "Not Found") },
        -> { stub_request(:get, host_url).to_return(status: 200, body: "<title>Cornerstone Payroll | Guam Payroll Portal</title>") }
      ].each do |answer|
        cache.clear
        WebMock.reset!
        answer.call
        expect(described_class.ready?("coral-ready")).to be(false)
      end
    end

    it "treats an enabled address as live in tests and a local production copy, without a request" do
      allow(described_class).to receive(:probing?).and_call_original

      expect(described_class.ready?("coral-ready")).to be(true)
      expect(a_request(:get, host_url)).not_to have_been_made
    end
  end

  describe "invite links (EmployeeLinks::AppUrl)" do
    let(:company) { create(:company, subdomain_slug: "coral-ready") }

    before { enable_employee_app!(company, subdomain: true) }

    it "uses the shared employee app until the company's address opens, then the address" do
      stub_request(:get, host_url).to_raise(SocketError)
      expect(EmployeeLinks::AppUrl.subdomain_live?(company)).to be(true)
      expect(EmployeeLinks::AppUrl.subdomain_ready?(company)).to be(false)
      expect(EmployeeLinks::AppUrl.invite_url(company, path: "activate", secret: "s3cret"))
        .to eq("#{EmployeeLinkHelpers::APP_URL}/activate#token=s3cret")
      expect(EmployeeLinks::AppUrl.sign_up_redirect_url(company)).to eq("#{EmployeeLinkHelpers::APP_URL}/sign-up")

      cache.clear
      stub_request(:get, host_url).to_return(status: 200, body: app_html)
      expect(EmployeeLinks::AppUrl.invite_url(company, path: "activate", secret: "s3cret"))
        .to eq("https://coral-ready.shimizu-technology.com/activate#token=s3cret")
    end

    it "never checks an address that is turned off" do
      company.client_operating_profiles.sole.update_columns(options: { "subdomain_enabled" => false })

      expect(EmployeeLinks::AppUrl.origin_for(company)).to eq(EmployeeLinkHelpers::APP_URL)
      expect(a_request(:get, host_url)).not_to have_been_made
    end

    it "accepts sign-up from the shared employee app or the company's own address, never another client's" do
      expect(EmployeeLinks.activation_origin_allowed?(company, EmployeeLinkHelpers::APP_URL)).to be(true)
      expect(EmployeeLinks.activation_origin_allowed?(company, "https://coral-ready.shimizu-technology.com")).to be(true)
      expect(EmployeeLinks.activation_origin_allowed?(company, "https://other-client.shimizu-technology.com")).to be(false)
    end
  end
end
