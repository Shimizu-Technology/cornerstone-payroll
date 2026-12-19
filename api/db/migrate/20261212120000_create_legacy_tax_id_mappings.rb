# frozen_string_literal: true

require_relative "support/tax_client_master_guards"
require_relative "support/tax_return_workflow_guards"
require_relative "support/tax_return_document_guards"
require_relative "support/tax_intake_guards"
require_relative "support/legacy_tax_id_mapping_guards"

# Phase 4 slice p4.02 (#994): the legacy Tax ID crosswalk.
#
# legacy_tax_id_mappings is an isolated Tax RLS table (RLS_TAX_PROTECTED_TABLES,
# never Payroll PROTECTED_TABLES) with ENABLE + FORCE ROW LEVEL SECURITY
# installed unconditionally here, so only the organization's Tax staff scope
# and the audited Tax system scope read or write it.
#
# The Tables 1-12 targets that had no legacy key gain a nullable
# legacy_source_id (the cornerstone-tax row ID), unique per organization like
# tax_clients and tax_returns already have, so a rerun of the migration finds
# each row it wrote instead of writing a duplicate. On the three tables whose
# runtime inserts are guarded (intake submissions, documents and workflow
# events), only the Tax system scope may set it, and never change it.
class CreateLegacyTaxIdMappings < ActiveRecord::Migration[8.1]
  TABLE = LegacyTaxIdMappingGuards::TABLE

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :entity_type, null: false
      t.bigint :legacy_id, null: false
      t.bigint :native_id, null: false
      t.timestamps null: false

      t.check_constraint "entity_type IN (#{quoted(LegacyTaxIdMappingGuards::ENTITY_TYPES)})", name: "#{TABLE}_entity_type_check"
      t.check_constraint "legacy_id > 0", name: "#{TABLE}_legacy_id_check"
      t.check_constraint "native_id > 0", name: "#{TABLE}_native_id_check"
    end

    add_index TABLE, %i[organization_id entity_type legacy_id], unique: true, name: "idx_#{TABLE}_legacy"
    add_index TABLE, %i[organization_id entity_type native_id], name: "idx_#{TABLE}_native"
    add_index TABLE, %i[organization_id entity_type native_id], unique: true,
      where: "entity_type NOT IN (#{quoted(LegacyTaxIdMappingGuards::SHARED_NATIVE_ENTITY_TYPES)})",
      name: "idx_#{TABLE}_native_unique"

    RlsDatabase.install_tax_policy!(connection, TABLE)
    execute LegacyTaxIdMappingGuards.schema_sql(current_schema)

    LegacyTaxIdMappingGuards::LEGACY_SOURCE_TABLES.each do |table|
      add_column table, :legacy_source_id, :string
      add_check_constraint table, "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id)) BETWEEN 1 AND 200",
        name: "#{table}_legacy_source_id_check"
      add_index table, %i[organization_id legacy_source_id], unique: true, where: "legacy_source_id IS NOT NULL",
        name: "idx_#{table}_legacy_source"
    end
    install_legacy_source_guards(true)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # These Tax tables FORCE row level security, so a role without BYPASSRLS
    # would see zero rows and drop migrated data. With row_security off,
    # PostgreSQL raises instead of filtering, so the check fails closed.
    execute "SET LOCAL row_security = off"
    migrated = LegacyTaxIdMappingGuards::LEGACY_SOURCE_TABLES.any? do |table|
      select_value("SELECT EXISTS (SELECT FROM #{table} WHERE legacy_source_id IS NOT NULL)")
    end
    if migrated || select_value("SELECT EXISTS (SELECT FROM #{TABLE})")
      raise ActiveRecord::IrreversibleMigration, "Migrated legacy Tax rows exist; remove them before rolling back"
    end

    install_legacy_source_guards(false)
    LegacyTaxIdMappingGuards::LEGACY_SOURCE_TABLES.each do |table|
      remove_index table, name: "idx_#{table}_legacy_source"
      remove_check_constraint table, name: "#{table}_legacy_source_id_check"
      remove_column table, :legacy_source_id
    end
    execute LegacyTaxIdMappingGuards.drop_sql(current_schema)
    drop_table TABLE
  end

  private

  # The guards' current definitions (DatabaseIntegrity's), with or without
  # the legacy_source_id checks. down restores them before the column goes.
  def install_legacy_source_guards(enabled)
    schema = current_schema
    execute TaxReturnWorkflowGuards.schema_sql(schema, include_legacy_source_id: enabled)
    execute TaxReturnDocumentGuards.schema_sql(schema, include_intake: true, include_legacy_source_id: enabled)
    execute TaxIntakeGuards.schema_sql(schema, include_legacy_source_id: enabled)
  end

  def quoted(values)
    values.map { |value| "'#{value}'" }.join(", ")
  end

  def current_schema
    select_value("SELECT current_schema()")
  end
end
