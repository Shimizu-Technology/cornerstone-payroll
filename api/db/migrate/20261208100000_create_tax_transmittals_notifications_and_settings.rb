# frozen_string_literal: true

require_relative "support/tax_client_master_guards"
require_relative "support/tax_transmittal_guards"

# Phase 2 build-ahead (#978): Tax Practice settings, numbered Tax document
# transmittals (TR-YYYY-NNNN) and Tax Practice notifications. Every table is
# an isolated Tax table: organization_id NOT NULL, row level security enabled
# and forced here with the Tax staff and Tax system policies, never a Payroll
# protected table, so a Tax-only firm without Firm Operations can use them
# and Payroll-only staff never see them.
#
# A transmittal's optional return, and a notification's return and
# transmittal, are tied to the same (organization_id, tax_client_id) by
# composite foreign keys, so nothing here can point at another client's or
# another organization's records. Transmittal numbers are unique per
# organization.
class CreateTaxTransmittalsNotificationsAndSettings < ActiveRecord::Migration[8.1]
  TABLES = TaxTransmittalGuards::TABLES
  MAX_CENTS = 99_999_999_999
  SLUG = "^[a-z][a-z0-9_]{0,59}$"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :tax_practice_settings do |t|
      t.references :organization, null: false, index: { unique: true }, foreign_key: { on_delete: :restrict }
      t.string :transmittal_prefix, null: false, default: "TR"
      t.integer :transmittal_sequence_year
      t.integer :transmittal_sequence_last, null: false, default: 0
      t.string :firm_name
      t.text :firm_address
      t.string :firm_phone
      t.string :firm_email
      t.string :pdf_footer_text
      t.text :transmittal_instructions
      t.integer :default_tax_year
      t.boolean :notify_on_transmittal_sent, null: false, default: false
      t.boolean :notify_on_transmittal_acknowledged, null: false, default: false
      t.timestamps null: false

      t.check_constraint "transmittal_prefix ~ '^[A-Z][A-Z0-9]{0,9}$'", name: "tax_practice_settings_prefix_check"
      t.check_constraint "transmittal_sequence_year IS NULL OR transmittal_sequence_year BETWEEN 1990 AND 2100",
        name: "tax_practice_settings_sequence_year_check"
      t.check_constraint "transmittal_sequence_last BETWEEN 0 AND 999999", name: "tax_practice_settings_sequence_last_check"
      t.check_constraint "default_tax_year IS NULL OR default_tax_year BETWEEN 1990 AND 2100",
        name: "tax_practice_settings_default_tax_year_check"
      {
        firm_name: 200, firm_address: 500, firm_phone: 40, firm_email: 320, pdf_footer_text: 300,
        transmittal_instructions: 2_000
      }.each do |column, limit|
        t.check_constraint "#{column} IS NULL OR char_length(#{column}) <= #{limit}", name: "tax_practice_settings_#{column}_length"
      end
    end

    # A transmittal's or notification's return must belong to its client. The
    # (id, tax_client_id, organization_id) key on tax_returns these foreign
    # keys point at, idx_tax_returns_client_tenant_key, is created and dropped
    # by 20261208060000_create_tax_return_documents (p2.06).

    create_table :tax_transmittals do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :tax_client_id, null: false
      t.bigint :tax_return_id
      t.string :transmittal_number, null: false
      t.integer :sequence_year
      t.integer :sequence_number
      t.string :status, null: false, default: "draft"
      t.date :transmittal_date, null: false
      t.jsonb :items, null: false, default: []
      t.text :notes
      t.string :recipient_name
      t.string :recipient_email
      t.timestamptz :sent_at
      t.timestamptz :acknowledged_at
      t.bigint :created_by_id
      t.string :legacy_created_by_name
      t.string :legacy_source_id
      t.timestamps null: false

      # Letters, digits, '.', '_' and '-' only: safe in a file name and a header.
      t.check_constraint "transmittal_number ~ '^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$'", name: "tax_transmittals_number_check"
      t.check_constraint <<~SQL.squish, name: "tax_transmittals_sequence_check"
        (sequence_year IS NULL AND sequence_number IS NULL)
        OR (sequence_year BETWEEN 1990 AND 2100 AND sequence_number BETWEEN 1 AND 999999)
      SQL
      t.check_constraint "status IN ('draft', 'sent', 'acknowledged')", name: "tax_transmittals_status_check"
      t.check_constraint <<~SQL.squish, name: "tax_transmittals_status_timestamps"
        (status = 'draft' AND sent_at IS NULL AND acknowledged_at IS NULL)
        OR (status = 'sent' AND sent_at IS NOT NULL AND acknowledged_at IS NULL)
        OR (status = 'acknowledged' AND sent_at IS NOT NULL AND acknowledged_at IS NOT NULL AND acknowledged_at >= sent_at)
      SQL
      # Every item is an object with a string kind and title and optional
      # whole-number quantity and amount_cents; the model checks keys and lengths.
      t.check_constraint <<~SQL.squish, name: "tax_transmittals_items_check"
        CASE WHEN jsonb_typeof(items) = 'array' THEN jsonb_array_length(items) <= 50 AND octet_length(items::text) <= 100000
          AND NOT jsonb_path_exists(items, '$[*] ? (@.type() != "object" || !exists(@.title) || @.title.type() != "string"
            || !exists(@.kind) || @.kind.type() != "string"
            || (exists(@.description) && @.description.type() != "string")
            || (exists(@.quantity) && (@.quantity.type() != "number" || @.quantity < 1 || @.quantity > 9999
              || @.quantity != @.quantity.floor()))
            || (exists(@.amount_cents) && (@.amount_cents.type() != "number" || @.amount_cents < 0
              || @.amount_cents > #{MAX_CENTS} || @.amount_cents != @.amount_cents.floor())))')
        ELSE false END
      SQL
      {
        notes: 5_000, recipient_name: 200, recipient_email: 320, legacy_created_by_name: 200
      }.each do |column, limit|
        t.check_constraint "#{column} IS NULL OR char_length(#{column}) <= #{limit}", name: "tax_transmittals_#{column}_length"
      end
      t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id)) BETWEEN 1 AND 200",
        name: "tax_transmittals_legacy_source_id_check"
    end
    add_index :tax_transmittals, %i[organization_id transmittal_number], unique: true, name: "idx_tax_transmittals_org_number"
    add_index :tax_transmittals, %i[id organization_id], unique: true, name: "idx_tax_transmittals_tenant_key"
    add_index :tax_transmittals, %i[id tax_client_id organization_id], unique: true, name: "idx_tax_transmittals_client_tenant_key"
    add_index :tax_transmittals, %i[organization_id sequence_year sequence_number], unique: true,
      where: "sequence_year IS NOT NULL", name: "idx_tax_transmittals_org_sequence"
    add_index :tax_transmittals, %i[organization_id legacy_source_id], unique: true, where: "legacy_source_id IS NOT NULL",
      name: "idx_tax_transmittals_legacy_source"
    add_index :tax_transmittals, %i[tax_client_id organization_id], name: "idx_tax_transmittals_client"
    add_index :tax_transmittals, %i[tax_return_id tax_client_id organization_id], where: "tax_return_id IS NOT NULL",
      name: "idx_tax_transmittals_return"
    add_index :tax_transmittals, %i[organization_id status created_at], name: "idx_tax_transmittals_org_status"
    add_index :tax_transmittals, %i[created_by_id organization_id], where: "created_by_id IS NOT NULL",
      name: "idx_tax_transmittals_created_by"
    add_tenant_foreign_key :tax_transmittals, :tax_clients, :tax_client_id
    add_client_foreign_key :tax_transmittals, :tax_returns, :tax_return_id
    add_tenant_foreign_key :tax_transmittals, :users, :created_by_id

    create_table :tax_practice_notifications do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :tax_client_id
      t.bigint :tax_return_id
      t.bigint :tax_transmittal_id
      t.string :kind, null: false
      t.string :channel, null: false, default: "in_app"
      t.string :status, null: false, default: "pending"
      t.string :recipient_email
      t.string :subject, null: false
      t.text :body_preview
      t.jsonb :metadata, null: false, default: {}
      t.string :failure_reason
      t.timestamptz :sent_at
      t.timestamptz :read_at
      t.timestamptz :dismissed_at
      t.bigint :created_by_id
      t.string :legacy_source_id
      t.timestamps null: false

      t.check_constraint "kind ~ '#{SLUG}'", name: "tax_practice_notifications_kind_check"
      t.check_constraint "channel IN ('email', 'in_app', 'manual')", name: "tax_practice_notifications_channel_check"
      t.check_constraint "status IN ('pending', 'sent', 'failed', 'read', 'dismissed')", name: "tax_practice_notifications_status_check"
      t.check_constraint "channel <> 'email' OR recipient_email IS NOT NULL", name: "tax_practice_notifications_email_recipient"
      t.check_constraint "char_length(btrim(subject)) BETWEEN 1 AND 200", name: "tax_practice_notifications_subject_check"
      t.check_constraint "jsonb_typeof(metadata) = 'object' AND octet_length(metadata::text) <= 8000",
        name: "tax_practice_notifications_metadata_check"
      # A return or transmittal is always reached through its client, so the
      # composite keys below always apply.
      t.check_constraint "(tax_return_id IS NULL AND tax_transmittal_id IS NULL) OR tax_client_id IS NOT NULL",
        name: "tax_practice_notifications_client_required"
      t.check_constraint "status <> 'sent' OR sent_at IS NOT NULL", name: "tax_practice_notifications_sent_at"
      t.check_constraint "status <> 'read' OR read_at IS NOT NULL", name: "tax_practice_notifications_read_at"
      t.check_constraint "status <> 'dismissed' OR dismissed_at IS NOT NULL", name: "tax_practice_notifications_dismissed_at"
      {
        recipient_email: 320, body_preview: 2_000, failure_reason: 200
      }.each do |column, limit|
        t.check_constraint "#{column} IS NULL OR char_length(#{column}) <= #{limit}", name: "tax_practice_notifications_#{column}_length"
      end
      t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id)) BETWEEN 1 AND 200",
        name: "tax_practice_notifications_legacy_source_id_check"
    end
    add_index :tax_practice_notifications, %i[organization_id status created_at], name: "idx_tax_practice_notifications_org_status"
    add_index :tax_practice_notifications, %i[organization_id legacy_source_id], unique: true,
      where: "legacy_source_id IS NOT NULL", name: "idx_tax_practice_notifications_legacy_source"
    add_index :tax_practice_notifications, %i[tax_client_id organization_id], where: "tax_client_id IS NOT NULL",
      name: "idx_tax_practice_notifications_client"
    add_index :tax_practice_notifications, %i[tax_return_id tax_client_id organization_id], where: "tax_return_id IS NOT NULL",
      name: "idx_tax_practice_notifications_return"
    add_index :tax_practice_notifications, %i[tax_transmittal_id tax_client_id organization_id],
      where: "tax_transmittal_id IS NOT NULL", name: "idx_tax_practice_notifications_transmittal"
    add_index :tax_practice_notifications, %i[created_by_id organization_id], where: "created_by_id IS NOT NULL",
      name: "idx_tax_practice_notifications_created_by"
    add_tenant_foreign_key :tax_practice_notifications, :tax_clients, :tax_client_id
    add_client_foreign_key :tax_practice_notifications, :tax_returns, :tax_return_id
    add_client_foreign_key :tax_practice_notifications, :tax_transmittals, :tax_transmittal_id
    add_tenant_foreign_key :tax_practice_notifications, :users, :created_by_id

    TABLES.each { |table| RlsDatabase.install_tax_policy!(connection, table) }
    execute TaxTransmittalGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TaxTransmittalGuards.drop_sql(current_schema)
    drop_table :tax_practice_notifications
    drop_table :tax_transmittals
    drop_table :tax_practice_settings
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end

  def add_tenant_foreign_key(table, parent, column)
    add_foreign_key table, parent, column: [ column, :organization_id ], primary_key: %i[id organization_id],
      name: "fk_#{table}_#{column.to_s.delete_suffix('_id')}_tenant", on_delete: :restrict
  end

  # (child_id, tax_client_id, organization_id) against the parent's unique
  # (id, tax_client_id, organization_id) key: the referenced record belongs to
  # the same client in the same organization.
  def add_client_foreign_key(table, parent, column)
    add_foreign_key table, parent, column: [ column, :tax_client_id, :organization_id ],
      primary_key: %i[id tax_client_id organization_id], name: "fk_#{table}_#{column.to_s.delete_suffix('_id')}_client",
      on_delete: :restrict
  end
end
