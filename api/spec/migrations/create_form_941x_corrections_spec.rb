# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261206020000_create_form_941x_corrections")
require Rails.root.join("db/migrate/20261206020100_protect_form_941x_retained_documents")
require Rails.root.join("db/migrate/20261206040000_add_amendment_links_to_agency_notices")

RSpec.describe CreateForm941xCorrections, :ddl do
  self.use_transactional_tests = false

  let(:migration) { described_class.new.tap { |m| m.verbose = false } }
  let(:retention_migration) { ProtectForm941xRetainedDocuments.new.tap { |m| m.verbose = false } }
  let(:amendment_links_migration) { AddAmendmentLinksToAgencyNotices.new.tap { |m| m.verbose = false } }
  let(:connection) { ApplicationRecord.connection }

  def table_exists?
    connection.select_value("SELECT to_regclass('form_941x_corrections') IS NOT NULL")
  end

  it "refuses to roll back while the retained-document guard migration is still applied" do
    expect { ApplicationRecord.transaction { migration.down } }
      .to raise_error(ActiveRecord::IrreversibleMigration, /Roll back 20261206020100_protect_form_941x_retained_documents before/)
    expect(table_exists?).to be(true)
    expect(DatabaseIntegrity.verify!).to be(true)
  end

  it "rolls back after the retained-document guard and comes back up in order" do
    ApplicationRecord.transaction do
      if connection.column_exists?(:agency_notices, :linked_form_941x_id)
        amendment_links_migration.down
        connection.execute("DELETE FROM schema_migrations WHERE version = '20261206040000'")
      end
      retention_migration.down
      connection.execute("DELETE FROM schema_migrations WHERE version = '20261206020100'")
      migration.down
      expect(table_exists?).to be(false)

      migration.up
      retention_migration.up
      connection.execute("INSERT INTO schema_migrations (version) VALUES ('20261206020100')")
      amendment_links_migration.up
      connection.execute("INSERT INTO schema_migrations (version) VALUES ('20261206040000')")
      expect(table_exists?).to be(true)
      raise ActiveRecord::Rollback
    end

    expect(table_exists?).to be(true)
    expect(DatabaseIntegrity.verify!).to be(true)
  end
end
