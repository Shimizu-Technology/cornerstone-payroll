# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxStaffAccess::EntranceUrl do
  describe ".resolve" do
    it "returns an explicit HTTPS TAX_STAFF_ENTRANCE_URL when it matches TAX_STAFF_ALLOWED_ORIGINS" do
      env = {
        "TAX_STAFF_ENTRANCE_URL" => "https://tax.example.test/staff/sign-in",
        "TAX_STAFF_ALLOWED_ORIGINS" => "https://tax.example.test,https://tax-staging.example.test"
      }

      expect(described_class.resolve(env: env)).to eq("https://tax.example.test/staff/sign-in")
    end

    it "returns an explicit HTTPS TAX_STAFF_ENTRANCE_URL when TAX_STAFF_ALLOWED_ORIGINS is not configured" do
      env = { "TAX_STAFF_ENTRANCE_URL" => "https://tax.example.test/staff/sign-in" }

      expect(described_class.resolve(env: env)).to eq("https://tax.example.test/staff/sign-in")
    end

    it "falls back to the first valid TAX_STAFF_ALLOWED_ORIGINS origin with /staff/sign-in appended" do
      env = {
        "TAX_STAFF_ALLOWED_ORIGINS" => "https://acme.shimizu-technology.com, https://tax.example.test/, https://other.example.test"
      }

      expect(described_class.resolve(env: env)).to eq("https://tax.example.test/staff/sign-in")
    end

    it "rejects http:// explicit URLs outside development and fails closed" do
      env = {
        "TAX_STAFF_ENTRANCE_URL" => "http://tax.example.test/staff/sign-in",
        "TAX_STAFF_ALLOWED_ORIGINS" => "https://tax.example.test"
      }

      expect(described_class.resolve(env: env)).to be_nil

      localhost_env = { "TAX_STAFF_ENTRANCE_URL" => "http://localhost:5174/staff/sign-in" }
      expect(described_class.resolve(env: localhost_env)).to be_nil
    end

    it "allows http:// only for localhost or 127.0.0.1 in development" do
      allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("development"))

      expect(described_class.resolve(env: {
        "TAX_STAFF_ENTRANCE_URL" => "http://localhost:5174/staff/sign-in",
        "TAX_STAFF_ALLOWED_ORIGINS" => "http://localhost:5174"
      })).to eq("http://localhost:5174/staff/sign-in")

      expect(described_class.resolve(env: {
        "TAX_STAFF_ENTRANCE_URL" => "http://127.0.0.1:5174/staff/sign-in",
        "TAX_STAFF_ALLOWED_ORIGINS" => "http://127.0.0.1:5174"
      })).to eq("http://127.0.0.1:5174/staff/sign-in")

      expect(described_class.resolve(env: {
        "TAX_STAFF_ENTRANCE_URL" => "http://tax.example.test/staff/sign-in"
      })).to be_nil
    end

    it "rejects an explicit TAX_STAFF_ENTRANCE_URL whose origin is not in TAX_STAFF_ALLOWED_ORIGINS (fails closed)" do
      env = {
        "TAX_STAFF_ENTRANCE_URL" => "https://unlisted.example.test/staff/sign-in",
        "TAX_STAFF_ALLOWED_ORIGINS" => "https://tax.example.test"
      }

      expect(described_class.resolve(env: env)).to be_nil
    end

    it "rejects Payroll client tenant subdomains" do
      env = {
        "TAX_STAFF_ENTRANCE_URL" => "https://acme.shimizu-technology.com/staff/sign-in"
      }

      expect(described_class.resolve(env: env)).to be_nil
    end

    it "rejects percent-encoded or non-LDH hosts before tenant subdomain checks" do
      expect(described_class.resolve(env: {
        "TAX_STAFF_ENTRANCE_URL" => "https://tenant%2Eshimizu-technology.com/staff/sign-in"
      })).to be_nil

      expect(described_class.resolve(env: {
        "TAX_STAFF_ALLOWED_ORIGINS" => "https://tenant%2Eshimizu-technology.com, https://tax.example.test"
      })).to eq("https://tax.example.test/staff/sign-in")
    end

    it "rejects out-of-range ports (0 and >65535) in explicit URLs and skips them in allowed origins" do
      expect(described_class.resolve(env: {
        "TAX_STAFF_ENTRANCE_URL" => "https://tax.example.test:0/staff/sign-in"
      })).to be_nil

      expect(described_class.resolve(env: {
        "TAX_STAFF_ENTRANCE_URL" => "https://tax.example.test:65536/staff/sign-in"
      })).to be_nil

      expect(described_class.resolve(env: {
        "TAX_STAFF_ALLOWED_ORIGINS" => "https://tax.example.test:0, https://tax.example.test:70000, https://tax.example.test:8443"
      })).to eq("https://tax.example.test:8443/staff/sign-in")
    end
  end

  describe ".resolve_for" do
    let(:env) { { "TAX_STAFF_ENTRANCE_URL" => "https://tax.example.test/staff/sign-in" } }
    let(:organization) { create(:organization, tax_staff_shared_login_enabled: true) }

    it "returns the legacy entrance only while shared login is on and the native master is off" do
      expect(described_class.resolve_for(organization, env: env)).to eq("https://tax.example.test/staff/sign-in")
      expect(described_class.resolve_for(nil, env: env)).to be_nil

      retired = create(:organization, tax_staff_shared_login_enabled: false)
      expect(described_class.resolve_for(retired, env: env)).to be_nil

      native_clock_master_on!(organization)
      expect(described_class.resolve_for(organization, env: env)).to be_nil
    end
  end

  describe ".native_workspace_on?" do
    let(:organization) { create(:organization) }

    it "follows the open Tax Practice workspace switch even when the native master is on" do
      expect(described_class.native_workspace_on?(organization)).to be(false)
      expect(described_class.native_workspace_on?(nil)).to be(false)

      native_only = create(:organization)
      native_clock_master_on!(native_only)
      expect(described_class.native_workspace_on?(native_only)).to be(false)

      TenantScope.as_system(reason: "Spec Tax workspace switch") do
        OrganizationModuleSwitch.create!(organization: organization, key: OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY,
          turned_on_at: Time.current)
      end
      expect(described_class.native_workspace_on?(organization)).to be(true)
    end
  end

  describe ".native_workspace_url" do
    around do |example|
      saved = ENV.fetch("FRONTEND_URL", nil)
      example.run
    ensure
      saved.nil? ? ENV.delete("FRONTEND_URL") : ENV["FRONTEND_URL"] = saved
    end

    it "is /tax on the staff console origin, or nil without a usable FRONTEND_URL" do
      ENV["FRONTEND_URL"] = "https://payroll.example.test/app"
      expect(described_class.native_workspace_url).to eq("https://payroll.example.test/tax")
      ENV["FRONTEND_URL"] = "https://payroll.example.test:8443/app"
      expect(described_class.native_workspace_url).to eq("https://payroll.example.test:8443/tax")

      [
        "not a url", "", "https://payroll.example.test:0/app", "https://payroll.example.test:70000/app",
        "https://user:secret@payroll.example.test/app", "https://payroll_example.test/app", "ftp://payroll.example.test/app"
      ].each do |value|
        ENV["FRONTEND_URL"] = value
        expect(described_class.native_workspace_url).to be_nil, "expected nil for #{value.inspect}"
      end
    end

    it "requires HTTPS outside development and test and rejects malformed host labels" do
      ENV["FRONTEND_URL"] = "http://payroll.example.test/app"
      expect(described_class.native_workspace_url).to eq("http://payroll.example.test/tax")

      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))
      expect(described_class.native_workspace_url).to be_nil
      ENV["FRONTEND_URL"] = "https://payroll.example.test/app"
      expect(described_class.native_workspace_url).to eq("https://payroll.example.test/tax")

      [ "https://payroll..example.test/app", "https://payroll.-invalid.example.test/app", "https://payroll.invalid-.example.test/app" ].each do |bad|
        ENV["FRONTEND_URL"] = bad
        expect(described_class.native_workspace_url).to be_nil
      end
    end
  end
end
