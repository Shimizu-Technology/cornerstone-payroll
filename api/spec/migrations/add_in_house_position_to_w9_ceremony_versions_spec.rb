# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261220120000_add_in_house_position_to_w9_ceremony_versions")

# Runs inside one transaction that is rolled back, so the schema is untouched.
RSpec.describe AddInHousePositionToW9CeremonyVersions, :ddl do
  include W9SpecHelpers

  self.use_transactional_tests = false

  let(:connection) { ApplicationRecord.connection }
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }

  def rolled_back
    ApplicationRecord.transaction do
      yield
      raise ActiveRecord::Rollback
    end
  ensure
    W9CeremonyVersion.reset_column_information
    DdlStatementCache.reset!
  end

  def in_house_columns
    connection.columns(:w9_ceremony_versions).map(&:name).grep(/\Ain_house_/)
  end

  it "drops the columns on the way down and restores them, with the guards intact, on the way up" do
    rolled_back do
      migration.down
      expect(in_house_columns).to be_empty
      expect(DatabaseIntegrity.verify!(connection)).to be(true)

      migration.up
      expect(in_house_columns).to eq(%w[in_house_position_at in_house_position_reference])
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "won't roll back once a version relies on the in-house position" do
    rolled_back do
      create_in_house_w9_ceremony!
      expect { migration.down }.to raise_error(ActiveRecord::IrreversibleMigration, /in-house position/)
    end
  end

  it "adds no table" do
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES) # 323 before the forms tracker (MVP-1) added 4; W-D's lock grants and W-B1's break types, the W-4 invites, kiosk legacy PINs and self-approval grants add 1 each, CP-1.5 adds its reports table and CP-2.2 its portal mappings table
  end
end
