# frozen_string_literal: true

require_relative "support/certified_payroll_guards"

# Certified payroll CP-0.4 (docs/certified-payroll/BUILD_PLAN.md): the wage
# determination revisions a project's regime layers are paid under, and each
# revision's trade rates. Nothing reads them until the rate resolver (CP-0.5),
# and the payroll.certified_payroll switch that unlocks the screens is
# demo-only and off by default.
#
# Both tables carry company_id, a composite tenant key (id, company_id) for the
# foreign keys that point at them, and the company RLS policy. A revision
# belongs to one regime layer of its project (a composite key through the
# layer, so its company and project must match) and its dates can't overlap
# another revision of the same layer. The foreign key makes a layer with a
# revision undeletable, and a trigger refuses a layer's date change that would
# leave a revision uncovered (CertifiedPayrollGuards, the CP-0.3 hand-off).
class CreateCertifiedPayrollWageDeterminationsAndRates < ActiveRecord::Migration[8.1]
  TABLES = %i[certified_payroll_wage_determinations certified_payroll_wd_rates].freeze
  WD_SOURCE_TYPES = %w[sam_dba sam_sca_govguam gdol_ch55].freeze
  CONSTRUCTION_TYPES = %w[building heavy highway residential multi service_procurement].freeze
  CHANGE_REASONS = %w[initial_award option_exercise annual_anniversary renewal scope_modification conformance].freeze
  CONFORMANCE_STATUSES = %w[none pending_dol approved denied].freeze
  MAX_DOCUMENT_BYTES = 10.megabytes
  MAX_RATE = 10_000
  REGIME_KEY_INDEX = "idx_certified_payroll_project_regimes_project_key"
  # Foreign key parents before their children, for the rollback lock.
  ROLLBACK_LOCK_ORDER = (%i[companies users certified_payroll_projects certified_payroll_project_regimes certified_payroll_classifications] + TABLES).freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    # The composite key a revision's foreign key points at, so a revision's
    # project is always its layer's project.
    add_index :certified_payroll_project_regimes, %i[id company_id project_id], unique: true, name: REGIME_KEY_INDEX

    create_wage_determinations
    create_rates

    execute CertifiedPayrollGuards.wd_schema_sql(connection.select_value("SELECT current_schema()"))
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration,
        "Certified payroll wage determinations and rates must be retained. Stop using the screens and roll back the application code."
    end

    drop_table :certified_payroll_wd_rates
    drop_table :certified_payroll_wage_determinations
    execute CertifiedPayrollGuards.drop_wd_sql
    remove_index :certified_payroll_project_regimes, name: REGIME_KEY_INDEX
  end

  private

  def quoted(values)
    values.map { |value| connection.quote(value) }.join(", ")
  end

  def create_wage_determinations
    create_table :certified_payroll_wage_determinations do |t|
      t.bigint :company_id, null: false
      t.bigint :project_id, null: false
      t.bigint :project_regime_id, null: false
      t.string :wd_number, null: false, limit: 80
      t.string :modification_number, null: false, limit: 40
      t.string :wd_source_type, null: false, limit: 30
      t.string :construction_type, limit: 30
      t.date :effective_on, null: false
      t.date :ends_on
      t.string :change_reason, null: false, default: "initial_award", limit: 30
      t.string :source_url, limit: 500
      # The incorporated WD PDF, in the private bucket (never a URL).
      t.string :source_document_storage_key, limit: 255
      t.string :source_document_filename, limit: 255
      t.string :source_document_content_type, limit: 100
      t.bigint :source_document_byte_size
      t.string :source_document_sha256, limit: 64
      t.datetime :source_document_uploaded_at
      t.bigint :source_document_uploaded_by_user_id
      t.bigint :created_by_user_id, null: false
      t.timestamps null: false

      t.index %i[id company_id], unique: true, name: "idx_certified_payroll_wds_tenant_key"
      t.index "project_regime_id, lower(btrim(wd_number)), lower(btrim(modification_number))", unique: true,
        name: "idx_certified_payroll_wds_revision"
      t.index %i[company_id project_id], name: "idx_certified_payroll_wds_project"
      t.index :source_document_storage_key, unique: true, where: "source_document_storage_key IS NOT NULL",
        name: "idx_certified_payroll_wds_document_key"
      t.index :created_by_user_id, name: "idx_certified_payroll_wds_created_by"
      t.index :source_document_uploaded_by_user_id, where: "source_document_uploaded_by_user_id IS NOT NULL",
        name: "idx_certified_payroll_wds_document_uploaded_by"

      t.check_constraint "wd_number = btrim(wd_number) AND char_length(wd_number) >= 1 AND wd_number !~ '[[:cntrl:]]'",
        name: "certified_payroll_wds_number_shape"
      t.check_constraint "modification_number = btrim(modification_number) AND char_length(modification_number) >= 1 AND modification_number !~ '[[:cntrl:]]'",
        name: "certified_payroll_wds_modification_shape"
      t.check_constraint "wd_source_type IN (#{quoted(WD_SOURCE_TYPES)})", name: "certified_payroll_wds_source_type_check"
      t.check_constraint "construction_type IS NULL OR construction_type IN (#{quoted(CONSTRUCTION_TYPES)})",
        name: "certified_payroll_wds_construction_type_check"
      t.check_constraint "change_reason IN (#{quoted(CHANGE_REASONS)})", name: "certified_payroll_wds_change_reason_check"
      t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "certified_payroll_wds_range_check"
      t.check_constraint "source_url IS NULL OR source_url ~ '^https?://[^[:space:][:cntrl:]]+$'", name: "certified_payroll_wds_source_url_check"
      t.check_constraint <<~SQL.squish, name: "certified_payroll_wds_document_check"
        (source_document_storage_key IS NULL AND source_document_filename IS NULL AND source_document_content_type IS NULL
          AND source_document_byte_size IS NULL AND source_document_sha256 IS NULL
          AND source_document_uploaded_at IS NULL AND source_document_uploaded_by_user_id IS NULL)
        OR (source_document_storage_key IS NOT NULL AND char_length(source_document_storage_key) >= 1
          AND source_document_filename IS NOT NULL AND char_length(source_document_filename) >= 1
          AND source_document_content_type IS NOT NULL AND source_document_content_type = 'application/pdf'
          AND source_document_byte_size IS NOT NULL AND source_document_byte_size BETWEEN 1 AND #{MAX_DOCUMENT_BYTES}
          AND source_document_sha256 IS NOT NULL AND source_document_sha256 ~ '^[0-9a-f]{64}$'
          AND source_document_uploaded_at IS NOT NULL AND source_document_uploaded_by_user_id IS NOT NULL)
      SQL
      # Two revisions of one layer never apply on the same date.
      t.exclusion_constraint "project_regime_id WITH =, daterange(effective_on, ends_on, '[]') WITH &&",
        using: :gist, name: "certified_payroll_wds_no_overlap"
    end

    add_foreign_key :certified_payroll_wage_determinations, :companies, on_delete: :restrict
    add_foreign_key :certified_payroll_wage_determinations, :certified_payroll_project_regimes,
      column: %i[project_regime_id company_id project_id], primary_key: %i[id company_id project_id],
      name: "fk_certified_payroll_wds_regime", on_delete: :restrict
    add_foreign_key :certified_payroll_wage_determinations, :users,
      column: :created_by_user_id, name: "fk_certified_payroll_wds_created_by", on_delete: :restrict
    add_foreign_key :certified_payroll_wage_determinations, :users,
      column: :source_document_uploaded_by_user_id, name: "fk_certified_payroll_wds_document_uploaded_by", on_delete: :restrict
  end

  def create_rates
    create_table :certified_payroll_wd_rates do |t|
      t.bigint :company_id, null: false
      t.bigint :wage_determination_id, null: false
      t.bigint :classification_id, null: false
      t.decimal :basic_hourly_rate, null: false, precision: 12, scale: 4
      t.decimal :fringe_hourly_rate, null: false, precision: 12, scale: 4, default: 0
      # An added classification the WD doesn't list, pending SF-1444 (CP-2.5 runs the workflow).
      t.boolean :is_conformance, null: false, default: false
      t.string :conformance_sf1444_status, null: false, default: "none", limit: 20
      t.date :conformance_retroactive_from
      t.bigint :created_by_user_id, null: false
      t.timestamps null: false

      t.index %i[wage_determination_id classification_id], unique: true, name: "idx_certified_payroll_wd_rates_trade"
      t.index %i[id company_id], unique: true, name: "idx_certified_payroll_wd_rates_tenant_key"
      t.index %i[classification_id company_id], name: "idx_certified_payroll_wd_rates_classification"
      t.index :company_id, name: "idx_certified_payroll_wd_rates_company"
      t.index :created_by_user_id, name: "idx_certified_payroll_wd_rates_created_by"

      t.check_constraint "basic_hourly_rate > 0 AND basic_hourly_rate <= #{MAX_RATE}", name: "certified_payroll_wd_rates_basic_check"
      t.check_constraint "fringe_hourly_rate >= 0 AND fringe_hourly_rate <= #{MAX_RATE}", name: "certified_payroll_wd_rates_fringe_check"
      t.check_constraint "conformance_sf1444_status IN (#{quoted(CONFORMANCE_STATUSES)})", name: "certified_payroll_wd_rates_conformance_status_check"
      t.check_constraint <<~SQL.squish, name: "certified_payroll_wd_rates_conformance_check"
        is_conformance
        OR (conformance_sf1444_status = 'none' AND conformance_retroactive_from IS NULL)
      SQL
    end

    add_foreign_key :certified_payroll_wd_rates, :companies, on_delete: :restrict
    add_foreign_key :certified_payroll_wd_rates, :certified_payroll_wage_determinations,
      column: %i[wage_determination_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_payroll_wd_rates_wd", on_delete: :restrict
    add_foreign_key :certified_payroll_wd_rates, :certified_payroll_classifications,
      column: %i[classification_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_payroll_wd_rates_classification", on_delete: :restrict
    add_foreign_key :certified_payroll_wd_rates, :users,
      column: :created_by_user_id, name: "fk_certified_payroll_wd_rates_created_by", on_delete: :restrict
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    TABLES.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
