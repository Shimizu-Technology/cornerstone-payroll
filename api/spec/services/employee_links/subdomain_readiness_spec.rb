# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

RSpec.describe EmployeeLinks::SubdomainReadiness do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:host_url) { "https://coral-ready.shimizu-technology.com/" }
  let(:app_html) { "<!doctype html><html><head><title>Employee app</title></head><body><div id=\"root\"></div></body></html>" }
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }
  let(:company) { create(:company, subdomain_slug: "coral-ready") }

  before do
    allow(RequestPathCache).to receive(:store).and_return(cache)
    allow(described_class).to receive(:probing?).and_return(true)
  end

  describe ".ready?" do
    it "is ready once the host serves the employee app over HTTPS, and remembers it" do
      stub = stub_request(:get, host_url).to_return(status: 200, body: app_html)

      expect(described_class.ready?(company)).to be(true)
      expect(described_class.ready?(company)).to be(true)
      expect(stub).to have_been_requested.once
    end

    it "isn't ready while DNS, TLS or the connection fails, and checks again after a few minutes" do
      stub_request(:get, host_url).to_raise(SocketError.new("getaddrinfo: nodename nor servname provided"))
      expect(described_class.ready?(company)).to be(false)

      # Within the window, the failure is remembered.
      stub_request(:get, host_url).to_return(status: 200, body: app_html)
      expect(described_class.ready?(company)).to be(false)

      travel(described_class::NOT_LIVE_TTL + 1.second) do
        expect(described_class.ready?(company)).to be(true)
      end
    end

    it "isn't ready for a timeout, a TLS error, a redirect, an error page or another site's page" do
      [
        -> { stub_request(:get, host_url).to_timeout },
        -> { stub_request(:get, host_url).to_raise(OpenSSL::SSL::SSLError) },
        -> { stub_request(:get, host_url).to_return(status: 301, headers: { "Location" => "https://www.shimizu-technology.com/" }) },
        -> { stub_request(:get, host_url).to_return(status: 404, body: "Not Found") },
        -> { stub_request(:get, host_url).to_return(status: 200, body: app_html + ("x" * (described_class::MAX_BODY_BYTES + 1))) },
        -> { stub_request(:get, host_url).to_return(status: 200, body: "<title>Cornerstone Payroll | Guam Payroll Portal</title>") }
      ].each do |answer|
        cache.clear
        WebMock.reset!
        answer.call
        expect(described_class.ready?(company)).to be(false)
      end
    end

    it "gives up on a page that trickles in past the deadline, with each read limited to the time left" do
      stub_request(:get, host_url).to_return(status: 200, body: app_html)
      timeouts = []
      allow_any_instance_of(Net::HTTP).to receive(:read_timeout=).and_wrap_original do |original, value|
        timeouts << value
        original.call(value)
      end
      # 1.5 seconds left to send, none left once the body arrives.
      left = [ 1.5, -1.5 ]
      allow(described_class).to receive(:remaining) { left.shift }

      expect(described_class.ready?(company)).to be(false)
      expect(timeouts).to include(1.5)
      expect(timeouts).to all(be <= described_class::READ_TIMEOUT)
    end

    it "never checks a malformed or reserved slug" do
      expect(described_class.ready?(Company.new(subdomain_slug: "evil.example/x#"))).to be(false)
      expect(described_class.ready?(Company.new(subdomain_slug: "payroll"))).to be(false)
      expect(a_request(:get, /.*/)).not_to have_been_made
    end

    it "checks only in hosted production, never in staging, a local production copy or tests" do
      allow(described_class).to receive(:probing?).and_call_original
      production = ActiveSupport::EnvironmentInquirer.new("production")

      expect(described_class.probing?(env: {}, environment: production)).to be(true)
      expect(described_class.probing?(env: { "DEPLOYMENT_ENV" => "staging" }, environment: production)).to be(false)
      expect(described_class.probing?(env: { "DEPLOYMENT_ENV" => "local" }, environment: production)).to be(false)
      expect(described_class.probing?(env: {}, environment: ActiveSupport::EnvironmentInquirer.new("test"))).to be(false)
      expect { described_class.probing?(env: { "DEPLOYMENT_ENV" => "bogus" }, environment: production) }
        .to raise_error(StagingOutboundPolicy::ConfigurationError)
    end

    it "fails closed when the deployment setting can't be read: not live, no request" do
      allow(described_class).to receive(:probing?).and_raise(StagingOutboundPolicy::ConfigurationError)

      expect(described_class.ready?(company)).to be(false)
      expect(a_request(:get, host_url)).not_to have_been_made
    end

    it "remembers the answer per company, so a slug given to another company is checked again" do
      stub_request(:get, host_url).to_return(status: 200, body: app_html)
      expect(described_class.ready?(company)).to be(true)

      # The slug moves: the old company gives it up, a new one takes it.
      company.update_columns(subdomain_slug: nil)
      successor = create(:company, subdomain_slug: "coral-ready")
      stub_request(:get, host_url).to_raise(SocketError)
      # Checked afresh, not the first company's remembered "live".
      expect(described_class.ready?(successor)).to be(false)
      expect(a_request(:get, host_url)).to have_been_made.twice
    end

    it "stops before sending the request once the overall deadline has passed" do
      stub = stub_request(:get, host_url).to_return(status: 200, body: app_html)
      stub_const("#{described_class}::DEADLINE_SECONDS", 0)

      expect(described_class.ready?(company)).to be(false)
      expect(stub).not_to have_been_requested
    end

    it "treats an enabled address as live in tests and a local production copy, without a request" do
      allow(described_class).to receive(:probing?).and_call_original

      expect(described_class.ready?(company)).to be(true)
      expect(a_request(:get, host_url)).not_to have_been_made
    end
  end

  describe "invite links (EmployeeLinks::AppUrl)" do
    before { enable_employee_app!(company, subdomain: true) }

    it "has no invite link while the company's address is on but not live, then uses the address" do
      stub_request(:get, host_url).to_raise(SocketError)
      expect(EmployeeLinks::AppUrl.subdomain_live?(company)).to be(true)
      expect(EmployeeLinks::AppUrl.subdomain_ready?(company)).to be(false)
      expect(EmployeeLinks::AppUrl.invite_url(company, path: "activate", secret: "s3cret")).to be_nil
      expect(EmployeeLinks::AppUrl.entry_url(company, path: "activate")).to be_nil
      expect { EmployeeLinks::AppUrl.require_live_address!(company) }
        .to raise_error(EmployeeLinks::Error, EmployeeLinks::AppUrl::NOT_LIVE)
      # Signed-in employees and sign-up redirects keep the address: those requests come from it.
      expect(EmployeeLinks::AppUrl.origin_for(company)).to eq("https://coral-ready.shimizu-technology.com")

      cache.clear
      stub_request(:get, host_url).to_return(status: 200, body: app_html)
      expect(EmployeeLinks::AppUrl.invite_url(company, path: "activate", secret: "s3cret"))
        .to eq("https://coral-ready.shimizu-technology.com/activate#token=s3cret")
      expect(EmployeeLinks::AppUrl.require_live_address!(company)).to eq("https://coral-ready.shimizu-technology.com")
    end

    it "words the not-live message for client managers, and leaves other messages and staff alone" do
      client = build(:user, role: :client)
      staff = build(:user, role: :admin)
      expect(EmployeeLinks::AppUrl.client_message_for(EmployeeLinks::AppUrl::NOT_LIVE, client)).to eq(EmployeeLinks::AppUrl::NOT_LIVE_FOR_CLIENT)
      expect(EmployeeLinks::AppUrl::NOT_LIVE_FOR_CLIENT).not_to include("Shimizu")
      expect(EmployeeLinks::AppUrl.client_message_for(EmployeeLinks::AppUrl::NOT_LIVE, staff)).to eq(EmployeeLinks::AppUrl::NOT_LIVE)
      expect(EmployeeLinks::AppUrl.client_message_for(EmployeeLinks::AppUrl::NOT_LIVE, nil)).to eq(EmployeeLinks::AppUrl::NOT_LIVE)
      expect(EmployeeLinks::AppUrl.client_message_for("Only active employees can be invited", client)).to eq("Only active employees can be invited")
    end

    it "refuses an invite before writing anything while the address isn't live" do
      stub_request(:get, host_url).to_raise(SocketError)
      staff = create(:user, role: :admin, company: company)
      employee = create(:employee, company: company, email: "tala@example.net")

      expect { invite!(employee, actor: staff) }.to raise_error(EmployeeLinks::Error, EmployeeLinks::AppUrl::NOT_LIVE)
      expect { invite!(employee, actor: staff, delivery: "code") }.to raise_error(EmployeeLinks::Error, EmployeeLinks::AppUrl::NOT_LIVE)
      expect(EmployeeAccountLink.where(employee: employee)).to be_empty
    end

    it "refuses a resend or a sign-up reset before calling Clerk or changing the invite" do
      stub_request(:get, host_url).to_return(status: 200, body: app_html)
      staff = create(:user, role: :admin, company: company)
      employee = create(:employee, company: company, email: "tala@example.net")
      link = invite!(employee, actor: staff, delivery: "code").link

      cache.clear
      stub_request(:get, host_url).to_raise(SocketError)
      clerk = instance_double(ClerkInvitationService)
      before = link.reload.attributes

      expect { EmployeeLinks::Resend.call(link: link, actor: staff, delivery: "code", clerk: clerk) }
        .to raise_error(EmployeeLinks::Error, EmployeeLinks::AppUrl::NOT_LIVE)
      expect { EmployeeLinks::ResetSignUp.call(link: link, actor: staff, delivery: "code", reason: "Wrong email", clerk: clerk) }
        .to raise_error(EmployeeLinks::Error, EmployeeLinks::AppUrl::NOT_LIVE)
      expect(link.reload.attributes).to eq(before)
    end

    it "never checks an address that is turned off" do
      company.client_operating_profiles.sole.update_columns(options: { "subdomain_enabled" => false })

      expect(EmployeeLinks::AppUrl.entry_url(company, path: "activate")).to eq("#{EmployeeLinkHelpers::APP_URL}/activate")
      expect { EmployeeLinks::AppUrl.require_live_address!(company) }.not_to raise_error
      expect(a_request(:get, host_url)).not_to have_been_made
    end
  end
end
