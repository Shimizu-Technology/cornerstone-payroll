# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261206235000_block_company_organization_moves_outside_rehome")

RSpec.describe BlockCompanyOrganizationMovesOutsideRehome, :ddl do
  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:connection) { ApplicationRecord.connection }

  def guard_installed?
    connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1 FROM pg_trigger t
        JOIN pg_class c ON c.oid = t.tgrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = current_schema() AND c.relname = 'companies'
          AND t.tgname = 'companies_organization_move_guard' AND NOT t.tgisinternal
      ) AND to_regprocedure('protect_companies_organization_move()') IS NOT NULL
    SQL
  end

  [ false, true ].each do |enforced|
    it "rolls down and reinstalls the guard with RLS enforcement #{enforced}, leaving owner moves working" do
      company = create(:company)
      destination = create(:organization, slug: "move-guard-migration-#{SecureRandom.hex(4)}")
      if enforced
        connection.execute("ALTER TABLE companies ENABLE ROW LEVEL SECURITY")
        connection.execute("ALTER TABLE companies FORCE ROW LEVEL SECURITY")
      end
      expect(guard_installed?).to be(true)

      migration.down
      expect(guard_installed?).to be(false)
      expect { connection.transaction(requires_new: true) { DatabaseIntegrity.verify!(connection) } }
        .to raise_error(/integrity guards missing: companies_organization_move_guard/)
      migration.down

      migration.up
      migration.up
      expect(guard_installed?).to be(true)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)

      # A data migration runs as the owner and can still move a company.
      TenantScope.as_system(reason: "Move a company as a migration would") do
        connection.execute("UPDATE companies SET organization_id = #{destination.id} WHERE id = #{company.id}")
        expect(company.reload.organization_id).to eq(destination.id)
      end

      forced = connection.select_value("SELECT relforcerowsecurity FROM pg_class WHERE oid = 'companies'::regclass")
      expect(forced).to be(enforced)
    end
  end
end
