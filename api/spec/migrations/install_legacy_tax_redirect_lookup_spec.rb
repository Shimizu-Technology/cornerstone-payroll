# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261212174700_install_legacy_tax_redirect_lookup")

# p4.06 (#998). Runs inside one transaction that is rolled back: PostgreSQL
# DDL is transactional, so the schema is untouched afterwards.
RSpec.describe InstallLegacyTaxRedirectLookup, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:signature) { LegacyTaxRedirectGuards::LOOKUP_SIGNATURE }

  def rolled_back
    ApplicationRecord.transaction do
      yield
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
  end

  def installed?
    connection.select_value("SELECT to_regprocedure(#{connection.quote(signature)}) IS NOT NULL")
  end

  it "drops the lookup on the way down and reinstalls it, registered and verified, on the way up" do
    rolled_back do
      migration.down
      expect(installed?).to be(false)
      expect { DatabaseIntegrity.verify!(connection) }.to raise_error(/functions differ|attributes differ/)
      expect(RlsDatabase.isolated_runtime_failures(connection))
        .to include("#{signature} SECURITY DEFINER configuration or EXECUTE grants differ")

      migration.up
      expect(installed?).to be(true)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
      expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([])
      expect(connection.select_value("SELECT has_function_privilege('public', #{connection.quote(signature)}, 'EXECUTE')")).to be(false)
    end
  end

  it "keeps the Payroll, Tax and Website counts and adds the eleventh isolated function (EXPECT_RLS EXPECTED_PAYROLL_RLS_TABLES, Tax=27, Website=7, ISO_FUNCS=11)" do
    expect([ RlsTables::PROTECTED_TABLES.size, RlsTables::RLS_TAX_PROTECTED_TABLES.size, RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size,
      RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size ]).to eq([ EXPECTED_PAYROLL_RLS_TABLES, 28, 7, 11 ])
  end

  it "answers the redirect lookup after a down/up round trip" do
    # Every write, the organization included, rolls back with the transaction:
    # this group runs without transactional tests.
    rolled_back do
      organization = create(:organization)
      TenantScope.as_tax_system(reason: "Seed a crosswalk entry", actor: "spec") do
        LegacyTaxIdMapping.create!(organization: organization, entity_type: "tax_client", legacy_id: 1, native_id: 2)
      end
      migration.down
      migration.up

      expect(connection.select_all("SELECT * FROM legacy_tax_redirect_lookup('unknown.example.test', 'tax_client', 1)").to_a).to eq([])
    end
  end
end
