# frozen_string_literal: true

require_relative "support/tax_client_master_guards"

# Phase 2 build-ahead (#971): the Tax Client Master (clients, contacts,
# dependents) and the organization's practice service catalog (service types,
# their tasks, and client assignments). Every table is an isolated Tax table:
# organization_id NOT NULL, row level security enabled and forced here with the
# Tax staff and Tax system policies, never a Payroll protected table.
#
# Children reference their parents through composite (id, organization_id)
# foreign keys, so a row can never point at another organization's client or
# service type, even in SQL. Date of birth and refund bank fields are Active
# Record encrypted text; the database never holds their plaintext.
class CreateTaxClientMasterAndServiceCatalog < ActiveRecord::Migration[8.1]
  TABLES = TaxClientMasterGuards::TABLES
  FILING_STATUSES = %w[
    single married_filing_jointly married_filing_separately head_of_household qualifying_surviving_spouse
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :tax_clients do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :client_type, null: false, default: "individual"
      t.string :first_name
      t.string :last_name
      t.string :business_name
      t.text :date_of_birth
      t.string :spouse_name
      t.text :spouse_dob
      t.string :filing_status
      t.text :mailing_address
      t.string :email
      t.string :phone
      t.string :notification_preference, null: false, default: "email"
      t.boolean :has_tax_returns, null: false, default: true
      t.boolean :is_new_client, null: false, default: true
      t.boolean :has_prior_year_return, null: false, default: false
      t.text :changes_from_prior_year
      t.boolean :denied_eic_actc, null: false, default: false
      t.integer :denied_eic_actc_year
      t.boolean :has_crypto_transactions, null: false, default: false
      t.text :other_income
      t.text :comments
      t.text :bank_routing_number
      t.text :bank_account_number
      t.string :bank_account_type
      t.boolean :wants_direct_deposit, null: false, default: false
      t.string :system_kind
      t.bigint :linked_company_id
      t.timestamptz :archived_at
      t.references :archived_by, index: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :legacy_source_id
      t.timestamps null: false

      t.check_constraint "client_type IN ('individual', 'business')", name: "tax_clients_client_type_check"
      t.check_constraint <<~SQL.squish, name: "tax_clients_name_check"
        (client_type = 'individual' AND char_length(btrim(first_name)) BETWEEN 1 AND 100
          AND char_length(btrim(last_name)) BETWEEN 1 AND 100)
        OR (client_type = 'business' AND char_length(btrim(business_name)) BETWEEN 1 AND 200)
      SQL
      t.check_constraint "first_name IS NULL OR char_length(first_name) <= 100", name: "tax_clients_first_name_length"
      t.check_constraint "last_name IS NULL OR char_length(last_name) <= 100", name: "tax_clients_last_name_length"
      t.check_constraint "business_name IS NULL OR char_length(business_name) <= 200", name: "tax_clients_business_name_length"
      t.check_constraint "filing_status IS NULL OR filing_status IN (#{FILING_STATUSES.map { |status| "'#{status}'" }.join(', ')})",
        name: "tax_clients_filing_status_check"
      t.check_constraint "notification_preference IN ('email', 'none')", name: "tax_clients_notification_preference_check"
      t.check_constraint "denied_eic_actc_year IS NULL OR denied_eic_actc_year BETWEEN 1990 AND 2100",
        name: "tax_clients_denied_eic_actc_year_check"
      t.check_constraint "bank_account_type IS NULL OR bank_account_type IN ('checking', 'savings')",
        name: "tax_clients_bank_account_type_check"
      t.check_constraint "system_kind IS NULL OR system_kind = 'internal'", name: "tax_clients_system_kind_check"
      t.check_constraint "system_kind IS NULL OR archived_at IS NULL", name: "tax_clients_internal_not_archived"
      t.check_constraint "(archived_at IS NULL) = (archived_by_id IS NULL)", name: "tax_clients_archive_fields"
      t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id)) BETWEEN 1 AND 200",
        name: "tax_clients_legacy_source_id_check"
    end

    add_index :tax_clients, %i[id organization_id], unique: true, name: "idx_tax_clients_tenant_key"
    add_index :tax_clients, :organization_id, unique: true, where: "system_kind IS NOT NULL",
      name: "idx_tax_clients_one_internal_per_organization"
    add_index :tax_clients, %i[organization_id legacy_source_id], unique: true, where: "legacy_source_id IS NOT NULL",
      name: "idx_tax_clients_legacy_source"
    add_index :tax_clients, "organization_id, lower(btrim(email))", where: "email IS NOT NULL",
      name: "idx_tax_clients_org_email"
    add_index :tax_clients, "organization_id, lower(last_name), lower(first_name)", name: "idx_tax_clients_org_name"
    add_index :tax_clients, "organization_id, lower(business_name)", where: "business_name IS NOT NULL",
      name: "idx_tax_clients_org_business_name"
    add_index :tax_clients, %i[organization_id archived_at], name: "idx_tax_clients_org_archived"
    add_index :tax_clients, :linked_company_id, where: "linked_company_id IS NOT NULL", name: "idx_tax_clients_linked_company"
    add_index :tax_clients, :archived_by_id, where: "archived_by_id IS NOT NULL", name: "idx_tax_clients_archived_by"
    # The linked Payroll company must be in the client's own organization. The
    # link itself is read across modules only with section 7216 consent (p2.07).
    add_foreign_key :tax_clients, :companies, column: %i[linked_company_id organization_id],
      primary_key: %i[id organization_id], name: "fk_tax_clients_linked_company_tenant", on_delete: :restrict

    create_table :tax_client_contacts do |t|
      t.bigint :organization_id, null: false
      t.bigint :tax_client_id, null: false
      t.string :first_name, null: false
      t.string :last_name, null: false
      t.string :email
      t.string :phone
      t.string :role
      t.boolean :is_primary, null: false, default: false
      t.timestamps null: false

      t.check_constraint "char_length(btrim(first_name)) BETWEEN 1 AND 100", name: "tax_client_contacts_first_name_check"
      t.check_constraint "char_length(btrim(last_name)) BETWEEN 1 AND 100", name: "tax_client_contacts_last_name_check"
      t.check_constraint "role IS NULL OR char_length(role) <= 100", name: "tax_client_contacts_role_check"
    end
    add_index :tax_client_contacts, %i[organization_id tax_client_id], name: "idx_tax_client_contacts_org_client"
    add_index :tax_client_contacts, :tax_client_id, unique: true, where: "is_primary",
      name: "idx_tax_client_contacts_one_primary"
    add_tenant_foreign_key :tax_client_contacts, :tax_clients, :tax_client_id

    create_table :tax_dependents do |t|
      t.bigint :organization_id, null: false
      t.bigint :tax_client_id, null: false
      t.string :name, null: false
      t.text :date_of_birth
      t.string :relationship
      t.integer :months_lived_with_client
      t.boolean :is_student, null: false, default: false
      t.boolean :is_disabled, null: false, default: false
      t.boolean :can_be_claimed_by_other, null: false, default: false
      t.timestamps null: false

      t.check_constraint "char_length(btrim(name)) BETWEEN 1 AND 200", name: "tax_dependents_name_check"
      t.check_constraint "relationship IS NULL OR char_length(relationship) <= 100", name: "tax_dependents_relationship_check"
      t.check_constraint "months_lived_with_client IS NULL OR months_lived_with_client BETWEEN 0 AND 12",
        name: "tax_dependents_months_check"
    end
    add_index :tax_dependents, %i[organization_id tax_client_id], name: "idx_tax_dependents_org_client"
    add_tenant_foreign_key :tax_dependents, :tax_clients, :tax_client_id

    create_table :practice_service_types do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :name, null: false
      t.text :description
      t.string :color
      t.integer :position, null: false, default: 0
      t.boolean :is_active, null: false, default: true
      t.timestamps null: false

      t.check_constraint "char_length(btrim(name)) BETWEEN 1 AND 120", name: "practice_service_types_name_check"
      t.check_constraint "description IS NULL OR char_length(description) <= 2000", name: "practice_service_types_description_check"
      t.check_constraint "color IS NULL OR color ~ '^#[0-9A-Fa-f]{6}$'", name: "practice_service_types_color_check"
      t.check_constraint "position BETWEEN 0 AND 10000", name: "practice_service_types_position_check"
    end
    add_index :practice_service_types, %i[id organization_id], unique: true, name: "idx_practice_service_types_tenant_key"
    add_index :practice_service_types, "organization_id, lower(btrim(name))", unique: true,
      name: "idx_practice_service_types_org_name"
    add_index :practice_service_types, %i[organization_id is_active position], name: "idx_practice_service_types_org_active"

    create_table :practice_service_tasks do |t|
      t.bigint :organization_id, null: false
      t.bigint :practice_service_type_id, null: false
      t.string :name, null: false
      t.text :description
      t.integer :position, null: false, default: 0
      t.boolean :is_active, null: false, default: true
      t.timestamps null: false

      t.check_constraint "char_length(btrim(name)) BETWEEN 1 AND 120", name: "practice_service_tasks_name_check"
      t.check_constraint "description IS NULL OR char_length(description) <= 2000", name: "practice_service_tasks_description_check"
      t.check_constraint "position BETWEEN 0 AND 10000", name: "practice_service_tasks_position_check"
    end
    add_index :practice_service_tasks, %i[id organization_id], unique: true, name: "idx_practice_service_tasks_tenant_key"
    add_index :practice_service_tasks, "practice_service_type_id, lower(btrim(name))", unique: true,
      name: "idx_practice_service_tasks_type_name"
    add_index :practice_service_tasks, %i[organization_id practice_service_type_id position],
      name: "idx_practice_service_tasks_org_type"
    add_tenant_foreign_key :practice_service_tasks, :practice_service_types, :practice_service_type_id

    create_table :tax_client_service_types do |t|
      t.bigint :organization_id, null: false
      t.bigint :tax_client_id, null: false
      t.bigint :practice_service_type_id, null: false
      t.timestamps null: false
    end
    add_index :tax_client_service_types, %i[tax_client_id practice_service_type_id], unique: true,
      name: "idx_tax_client_service_types_unique"
    add_index :tax_client_service_types, %i[organization_id practice_service_type_id],
      name: "idx_tax_client_service_types_org_type"
    add_tenant_foreign_key :tax_client_service_types, :tax_clients, :tax_client_id
    add_tenant_foreign_key :tax_client_service_types, :practice_service_types, :practice_service_type_id

    TABLES.each do |table|
      add_foreign_key table, :organizations, on_delete: :restrict unless foreign_key_exists?(table, :organizations)
      RlsDatabase.install_tax_policy!(connection, table)
    end
    execute TaxClientMasterGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TaxClientMasterGuards.drop_sql(current_schema)
    TABLES.reverse_each { |table| drop_table table }
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end

  def add_tenant_foreign_key(table, parent, column)
    add_foreign_key table, parent, column: [ column, :organization_id ], primary_key: %i[id organization_id],
      name: "fk_#{table}_#{column.to_s.delete_suffix('_id')}_tenant", on_delete: :restrict
  end
end
