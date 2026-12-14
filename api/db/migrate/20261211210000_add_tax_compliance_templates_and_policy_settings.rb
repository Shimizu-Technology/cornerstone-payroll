# frozen_string_literal: true

require_relative "support/tax_client_master_guards"
require_relative "support/tax_compliance_template_guards"

# Phase 4 slice p4.01: editable, versioned Tax compliance templates
# (Rev. Proc. 2013-14 §7216 consents, public intake notice, auxiliary
# contractor notice) and editable compliance policy settings on
# tax_practice_settings (hosting region policy, expected regions, retention
# floors, backup Object Lock days, infected-file handling, contractor notice
# acknowledgement).
#
# tax_compliance_templates is an isolated Tax table (organization_id NOT NULL,
# forced Tax RLS policies installed here, registered in
# RlsTables::RLS_TAX_PROTECTED_TABLES — never in Payroll's PROTECTED_TABLES).
class AddTaxComplianceTemplatesAndPolicySettings < ActiveRecord::Migration[8.1]
  TABLE = TaxComplianceTemplateGuards::TABLE
  USE_KEYS = %w[payroll_entity_link advisory_cross_service].freeze
  DISCLOSURE_KEYS = %w[third_party_disclosure portal_third_party_access].freeze
  NOTICE_KEYS = %w[public_intake_notice auxiliary_contractor_notice].freeze
  TEMPLATE_KEYS = (USE_KEYS + DISCLOSURE_KEYS + NOTICE_KEYS).freeze
  STATUSES = %w[draft active superseded].freeze
  HOSTING_REGION_POLICIES = %w[us_only us_preferred_interim_apac custom].freeze
  INFECTED_FILE_POLICIES = %w[delete_immediately quarantine_incident_hold].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :template_key, null: false
      t.string :consent_kind
      t.string :version, limit: 50, null: false
      t.string :status, null: false, default: "draft"
      t.string :title, limit: 200, null: false
      t.text :body_text, null: false
      t.string :body_sha256, limit: 64, null: false
      t.integer :default_expiry_days
      t.string :change_note, limit: 500
      t.bigint :supersedes_id
      t.timestamptz :effective_at
      t.timestamptz :superseded_at
      t.bigint :created_by_id
      t.bigint :published_by_id
      t.timestamps null: false

      t.check_constraint "template_key IN (#{quoted(TEMPLATE_KEYS)})", name: "#{TABLE}_template_key_check"
      t.check_constraint <<~SQL.squish, name: "#{TABLE}_consent_kind_check"
        (template_key IN (#{quoted(USE_KEYS)}) AND consent_kind IS NOT NULL AND consent_kind = 'use')
        OR (template_key IN (#{quoted(DISCLOSURE_KEYS)}) AND consent_kind IS NOT NULL AND consent_kind = 'disclosure')
        OR (template_key IN (#{quoted(NOTICE_KEYS)}) AND consent_kind IS NULL)
      SQL
      t.check_constraint "char_length(btrim(version)) BETWEEN 1 AND 50", name: "#{TABLE}_version_check"
      t.check_constraint "status IN (#{quoted(STATUSES)})", name: "#{TABLE}_status_check"
      t.check_constraint "char_length(btrim(title)) BETWEEN 1 AND 200", name: "#{TABLE}_title_check"
      t.check_constraint "char_length(btrim(body_text)) BETWEEN 1 AND 50000", name: "#{TABLE}_body_text_check"
      t.check_constraint "body_sha256 ~ '^[0-9a-f]{64}$'", name: "#{TABLE}_body_sha256_check"
      t.check_constraint <<~SQL.squish, name: "#{TABLE}_default_expiry_days_check"
        (consent_kind IS NOT NULL AND default_expiry_days IS NOT NULL AND default_expiry_days BETWEEN 1 AND 1095)
        OR (consent_kind IS NULL AND default_expiry_days IS NULL)
      SQL
      t.check_constraint "change_note IS NULL OR char_length(change_note) <= 500", name: "#{TABLE}_change_note_length"
      t.check_constraint "supersedes_id IS NULL OR supersedes_id <> id", name: "#{TABLE}_supersedes_not_self"
      t.check_constraint <<~SQL.squish, name: "#{TABLE}_status_coherence_check"
        (status = 'draft' AND effective_at IS NULL AND superseded_at IS NULL AND published_by_id IS NULL)
        OR (status = 'active' AND effective_at IS NOT NULL AND superseded_at IS NULL AND change_note IS NOT NULL AND char_length(btrim(change_note)) BETWEEN 1 AND 500)
        OR (status = 'superseded' AND effective_at IS NOT NULL AND superseded_at IS NOT NULL AND superseded_at >= effective_at AND change_note IS NOT NULL AND char_length(btrim(change_note)) BETWEEN 1 AND 500)
      SQL
    end

    add_index TABLE, %i[id organization_id], unique: true, name: "idx_#{TABLE}_tenant_key"
    add_index TABLE, %i[organization_id template_key version], unique: true, name: "idx_#{TABLE}_org_key_version"
    add_index TABLE, %i[organization_id template_key], unique: true, where: "status = 'active'",
      name: "idx_#{TABLE}_active_key"
    add_index TABLE, %i[organization_id template_key status], name: "idx_#{TABLE}_org_key_status"
    add_index TABLE, %i[supersedes_id organization_id], where: "supersedes_id IS NOT NULL",
      name: "idx_#{TABLE}_supersedes"
    add_index TABLE, :created_by_id, where: "created_by_id IS NOT NULL", name: "idx_#{TABLE}_created_by"
    add_index TABLE, :published_by_id, where: "published_by_id IS NOT NULL", name: "idx_#{TABLE}_published_by"

    add_foreign_key TABLE, TABLE, column: %i[supersedes_id organization_id], primary_key: %i[id organization_id],
      name: "fk_#{TABLE}_supersedes_tenant", on_delete: :restrict
    add_foreign_key TABLE, :users, column: :created_by_id, name: "fk_#{TABLE}_created_by", on_delete: :restrict
    add_foreign_key TABLE, :users, column: :published_by_id, name: "fk_#{TABLE}_published_by", on_delete: :restrict

    RlsDatabase.install_tax_policy!(connection, TABLE)

    change_table :tax_practice_settings, bulk: true do |t|
      t.string :hosting_region_policy, null: false, default: "us_only"
      t.string :expected_storage_region, limit: 64, null: false, default: "us-west-2"
      t.string :expected_backup_region, limit: 64, null: false, default: "us-west-2"
      t.string :expected_scan_region, limit: 64, null: false, default: "us-west-2"
      t.string :expected_database_region, limit: 64, null: false, default: "aws-us-west-2"
      t.integer :default_consent_expiry_days, null: false, default: 365
      t.integer :return_retention_years, null: false, default: 7
      t.integer :archive_retention_years, null: false, default: 7
      t.integer :consent_retention_years, null: false, default: 7
      t.integer :audit_log_retention_years, null: false, default: 7
      t.integer :intake_unconverted_retention_days, null: false, default: 90
      t.integer :intake_rejected_retention_days, null: false, default: 30
      t.integer :public_intake_abandon_hours, null: false, default: 48
      t.integer :backup_object_lock_days, null: false, default: 30
      t.string :infected_file_policy, null: false, default: "delete_immediately"
      t.string :contractor_notice_version, limit: 50
      t.timestamptz :contractor_notice_acknowledged_at
    end

    add_check_constraint :tax_practice_settings,
      "hosting_region_policy IN (#{quoted(HOSTING_REGION_POLICIES)})",
      name: "tax_practice_settings_hosting_region_policy_check"
    %w[expected_storage_region expected_backup_region expected_scan_region expected_database_region].each do |column|
      add_check_constraint :tax_practice_settings,
        "char_length(btrim(#{column})) BETWEEN 1 AND 64",
        name: "tax_practice_settings_#{column}_check"
    end
    add_check_constraint :tax_practice_settings,
      "default_consent_expiry_days BETWEEN 1 AND 1095",
      name: "tax_practice_settings_default_consent_expiry_days_check"
    %w[return_retention_years archive_retention_years consent_retention_years].each do |column|
      add_check_constraint :tax_practice_settings,
        "#{column} BETWEEN 3 AND 15",
        name: "tax_practice_settings_#{column}_check"
    end
    add_check_constraint :tax_practice_settings,
      "audit_log_retention_years BETWEEN 6 AND 15",
      name: "tax_practice_settings_audit_log_retention_years_check"
    add_check_constraint :tax_practice_settings,
      "intake_unconverted_retention_days BETWEEN 7 AND 365",
      name: "tax_practice_settings_intake_unconverted_retention_days_check"
    add_check_constraint :tax_practice_settings,
      "intake_rejected_retention_days BETWEEN 7 AND 365",
      name: "tax_practice_settings_intake_rejected_retention_days_check"
    add_check_constraint :tax_practice_settings,
      "public_intake_abandon_hours BETWEEN 1 AND 168",
      name: "tax_practice_settings_public_intake_abandon_hours_check"
    add_check_constraint :tax_practice_settings,
      "backup_object_lock_days BETWEEN 7 AND 365",
      name: "tax_practice_settings_backup_object_lock_days_check"
    add_check_constraint :tax_practice_settings,
      "infected_file_policy IN (#{quoted(INFECTED_FILE_POLICIES)})",
      name: "tax_practice_settings_infected_file_policy_check"
    add_check_constraint :tax_practice_settings,
      "contractor_notice_version IS NULL OR char_length(btrim(contractor_notice_version)) BETWEEN 1 AND 50",
      name: "tax_practice_settings_contractor_notice_version_check"

    execute TaxComplianceTemplateGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TaxComplianceTemplateGuards.drop_sql(current_schema)

    %w[
      tax_practice_settings_contractor_notice_version_check
      tax_practice_settings_infected_file_policy_check
      tax_practice_settings_backup_object_lock_days_check
      tax_practice_settings_public_intake_abandon_hours_check
      tax_practice_settings_intake_rejected_retention_days_check
      tax_practice_settings_intake_unconverted_retention_days_check
      tax_practice_settings_audit_log_retention_years_check
      tax_practice_settings_consent_retention_years_check
      tax_practice_settings_archive_retention_years_check
      tax_practice_settings_return_retention_years_check
      tax_practice_settings_default_consent_expiry_days_check
      tax_practice_settings_expected_database_region_check
      tax_practice_settings_expected_scan_region_check
      tax_practice_settings_expected_backup_region_check
      tax_practice_settings_expected_storage_region_check
      tax_practice_settings_hosting_region_policy_check
    ].each do |constraint_name|
      remove_check_constraint :tax_practice_settings, name: constraint_name
    end

    change_table :tax_practice_settings, bulk: true do |t|
      t.remove :hosting_region_policy, :expected_storage_region, :expected_backup_region, :expected_scan_region,
        :expected_database_region, :default_consent_expiry_days, :return_retention_years, :archive_retention_years,
        :consent_retention_years, :audit_log_retention_years, :intake_unconverted_retention_days,
        :intake_rejected_retention_days, :public_intake_abandon_hours, :backup_object_lock_days,
        :infected_file_policy, :contractor_notice_version, :contractor_notice_acknowledged_at
    end

    drop_table TABLE
  end

  private

  def quoted(values)
    values.map { |value| "'#{value}'" }.join(", ")
  end

  def current_schema
    select_value("SELECT current_schema()")
  end
end
