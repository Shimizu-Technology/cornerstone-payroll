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
end
