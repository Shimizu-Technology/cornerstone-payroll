# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261212193906_add_tax_practice_native_clock_master_switch_key")

# p4.05 (#997). Runs inside one transaction that is rolled back: PostgreSQL
# DDL is transactional, so the schema is untouched afterwards.
RSpec.describe AddTaxPracticeNativeClockMasterSwitchKey, :ddl do
  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:key) { described_class::NATIVE_CLOCK_MASTER_KEY }
  let(:other_keys) { OrganizationModuleSwitch::KEYS - [ key ] }

  def rolled_back
    ApplicationRecord.transaction do
      yield
      raise ActiveRecord::Rollback
    end
  ensure
    DdlStatementCache.reset!
  end

  def key_check
    connection.select_one(<<~SQL)
      SELECT pg_get_constraintdef(oid) AS definition, convalidated FROM pg_constraint
      WHERE conrelid = 'organization_module_switches'::regclass AND conname = 'organization_module_switches_key_check'
    SQL
  end

  def insert_switch(organization)
    connection.exec_insert(<<~SQL)
      INSERT INTO organization_module_switches (organization_id, key, turned_on_at, checks, created_at, updated_at)
      VALUES (#{organization.id}, #{connection.quote(key)}, now(), '{}', now(), now())
    SQL
  end

  it "rolls back to the allowlist without the key, keeping every other key, and comes back up validated, twice" do
    rolled_back do
      migration.down
      expect(key_check["definition"]).not_to include(key)
      other_keys.each { |other| expect(key_check["definition"]).to include(other) }

      migration.up
      expect(key_check).to include("convalidated" => true)
      expect(key_check["definition"]).to include(key, *other_keys)
      migration.up
      expect(key_check["definition"].scan(key).size).to eq(1)
    end
    expect(key_check["definition"]).to include(key)
  end

  it "refuses to roll back while the switch has any history" do
    rolled_back do
      organization = create(:organization)
      insert_switch(organization)
      expect { migration.down }.to raise_error(ActiveRecord::IrreversibleMigration, /history must be retained/)
    end
    expect(connection.select_value("SELECT count(*) FROM organization_module_switches WHERE key = #{connection.quote(key)}")).to eq(0)
  end
end
