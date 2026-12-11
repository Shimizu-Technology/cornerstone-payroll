# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxComplianceRegionCheck do
  describe ".classify_region" do
    it "classifies US regions vs non-US regions vs unset" do
      %w[us-west-2 us-east-1 us-gov-west-1 aws-us-west-2 aws-us-east-2 oregon ohio virginia].each do |region|
        expect(described_class.classify_region(region)).to eq("us"), region
      end
      %w[ap-southeast-1 singapore eu-west-1 ap-northeast-1].each do |region|
        expect(described_class.classify_region(region)).to eq("non_us"), region
      end
      expect(described_class.classify_region(nil)).to eq("unset")
      expect(described_class.classify_region("   ")).to eq("unset")
    end
  end

  describe ".evaluate" do
    let(:us_env) do
      {
        "TAX_STORAGE_REGION" => "us-west-2",
        "TAX_BACKUP_S3_REGION" => "us-west-2",
        "UPLOAD_SCAN_REGION" => "us-west-2",
        "TAX_DATABASE_REGION" => "aws-us-west-2",
        "RENDER_REGION" => "oregon"
      }
    end
    let(:apac_env) do
      {
        "TAX_STORAGE_REGION" => "ap-southeast-1",
        "TAX_BACKUP_S3_REGION" => "ap-southeast-1",
        "UPLOAD_SCAN_REGION" => "ap-southeast-1",
        "RENDER_REGION" => "singapore"
      }
    end

    it "passes when all configured live regions are US and match expected settings under us_only" do
      result = described_class.evaluate(setting: TaxPracticeSetting.new, env: us_env, demo: false)
      expect(result.passed?).to be(true)
      expect(result.status).to eq("compliant")
      expect(result.mismatches).to be_empty
    end

    it "fails for a live org under us_only when any live Tax region is non-US or mismatches expected region" do
      result = described_class.evaluate(setting: TaxPracticeSetting.new, env: apac_env, demo: false)
      expect(result.passed?).to be(false)
      expect(result.status).to eq("mismatch")
      expect(result.mismatches).to include(a_string_matching(/TAX_STORAGE_REGION \(ap-southeast-1\) is outside the United States/))

      wrong_us = us_env.merge("TAX_STORAGE_REGION" => "us-east-1")
      mismatch = described_class.evaluate(setting: TaxPracticeSetting.new, env: wrong_us, demo: false)
      expect(mismatch.passed?).to be(false)
      expect(mismatch.mismatches).to include(a_string_matching(/TAX_STORAGE_REGION \(us-east-1\) does not match expected region us-west-2/))
    end

    it "fails closed when TAX_DATABASE_REGION is unset under us_only with require_configured: true" do
      without_db_region = us_env.except("TAX_DATABASE_REGION")
      result = described_class.evaluate(setting: TaxPracticeSetting.new, env: without_db_region, demo: false, require_configured: true)
      expect(result.passed?).to be(false)
      expect(result.mismatches).to include(a_string_matching(/TAX_DATABASE_REGION is not set/))
    end

    it "exempts demo organizations while still surfacing advisory mismatch details" do
      result = described_class.evaluate(setting: TaxPracticeSetting.new, env: apac_env, demo: true)
      expect(result.passed?).to be(true)
      expect(result.demo_exempt).to be(true)
      expect(result.status).to eq("exempt_demo")
      expect(result.mismatches).not_to be_empty
    end

    it "passes when hosting_region_policy is us_preferred_interim_apac or custom" do
      %w[us_preferred_interim_apac custom].each do |policy|
        setting = TaxPracticeSetting.new(hosting_region_policy: policy)
        result = described_class.evaluate(setting: setting, env: apac_env, demo: false)
        expect(result.passed?).to be(true)
        expect(result.status).to eq("compliant")
      end
    end
  end

  describe "OrganizationModuleSwitchService tax_hosting_region_ready check" do
    let(:live_org) { create(:organization, demo: false) }
    let(:demo_org) { create(:organization, demo: true) }

    before do
      allow(OrganizationAdminMfaEnrollment).to receive(:status).and_return(:enrolled)
      RlsDatabase.reset_isolated_runtime_cache!
    end

    around do |example|
      keys = %w[TAX_STORAGE_REGION TAX_BACKUP_S3_REGION UPLOAD_SCAN_REGION TAX_DATABASE_REGION RENDER_REGION]
      saved = keys.index_with { |k| ENV[k] }
      keys.each { |k| ENV.delete(k) }
      example.run
    ensure
      saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    end

    def region_check(org)
      OrganizationModuleSwitchService
        .evaluate_readiness(org, OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY)
        .find { |check| check.key == "tax_hosting_region_ready" }
    end

    it "blocks live orgs on non-US regions under default us_only policy, exempts demo orgs, and passes once policy or regions align" do
      ENV["TAX_STORAGE_REGION"] = "ap-southeast-1"
      ENV["TAX_BACKUP_S3_REGION"] = "ap-southeast-1"
      ENV["UPLOAD_SCAN_REGION"] = "ap-southeast-1"

      expect(region_check(live_org)).to have_attributes(status: "failed", blocking?: true)
      expect(region_check(demo_org)).to have_attributes(status: "passed", blocking?: false)

      TenantScope.with_tax_staff(live_org.id) do
        TaxPracticeSetting.create!(organization: live_org, hosting_region_policy: "us_preferred_interim_apac")
      end
      expect(region_check(live_org)).to have_attributes(status: "passed", blocking?: false)

      TenantScope.with_tax_staff(live_org.id) do
        TaxPracticeSetting.for_organization(live_org).first!.update!(hosting_region_policy: "us_only")
      end
      ENV["TAX_STORAGE_REGION"] = "us-west-2"
      ENV["TAX_BACKUP_S3_REGION"] = "us-west-2"
      ENV["UPLOAD_SCAN_REGION"] = "us-west-2"
      ENV["TAX_DATABASE_REGION"] = "aws-us-west-2"
      expect(region_check(live_org)).to have_attributes(status: "passed", blocking?: false)
    end
  end

  describe "OrganizationModuleSwitchService inside guarded Payroll system scope", :no_transaction do
    self.use_transactional_tests = false

    before do
      allow(OrganizationAdminMfaEnrollment).to receive(:status).and_return(:enrolled)
      RlsDatabase.reset_isolated_runtime_cache!
    end

    around do |example|
      keys = %w[TAX_STORAGE_REGION TAX_BACKUP_S3_REGION UPLOAD_SCAN_REGION TAX_DATABASE_REGION RENDER_REGION]
      saved = keys.index_with { |k| ENV[k] }
      keys.each { |k| ENV.delete(k) }
      example.run
    ensure
      saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    end

    it "reads saved TaxPracticeSetting on a separate Tax scope boundary while inside TenantScope.as_system" do
      org = create(:organization, demo: false, slug: "region-check-system-#{SecureRandom.hex(6)}")
      TenantScope.with_tax_staff(org.id) do
        TaxPracticeSetting.create!(organization: org, hosting_region_policy: "us_preferred_interim_apac")
      end

      ENV["TAX_STORAGE_REGION"] = "ap-southeast-1"
      ENV["TAX_BACKUP_S3_REGION"] = "ap-southeast-1"
      ENV["UPLOAD_SCAN_REGION"] = "ap-southeast-1"
      ENV["TAX_DATABASE_REGION"] = "aws-ap-southeast-1"

      check = TenantScope.as_system(reason: "Verify module switches readiness inside guarded admin scope") do
        OrganizationModuleSwitchService
          .evaluate_readiness(org, OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY)
          .find { |item| item.key == "tax_hosting_region_ready" }
      end

      expect(check).to have_attributes(status: "passed", blocking?: false)
    ensure
      if org
        TenantScope.with_tax_staff(org.id) { TaxPracticeSetting.for_organization(org).delete_all }
        TenantScope.as_system(reason: "Clean up non-transactional spec organization") do
          FinanceBook.where(organization_id: org.id).delete_all
          OrganizationEntitlement.where(organization_id: org.id).delete_all
          OrganizationSubscription.where(organization_id: org.id).delete_all if defined?(OrganizationSubscription)
          org.delete
        end
      end
    end
  end
end
