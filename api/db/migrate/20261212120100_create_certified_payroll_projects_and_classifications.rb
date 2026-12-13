# frozen_string_literal: true

require_relative "support/certified_payroll_guards"

# Certified payroll CP-0.3 (docs/certified-payroll/BUILD_PLAN.md): the company's
# certified payroll projects, the wage regimes layered on each project, and the
# company's classification (craft) list. Nothing reads them until later slices,
# and the payroll.certified_payroll switch that unlocks the screens is
# demo-only and off by default.
#
# Every table carries company_id, a composite tenant key (id, company_id) for
# the foreign keys that point at it, and the company RLS policy. Projects and
# classifications are archived, never deleted (CertifiedPayrollGuards); a
# regime layer can be removed only until something references it. Per-project
# line settings default to the conservative values in SR-02 and SR-08.
# regime_key lists the four regimes seeded by CP-0.2.
class CreateCertifiedPayrollProjectsAndClassifications < ActiveRecord::Migration[8.1]
  TABLES = %i[certified_payroll_projects certified_payroll_project_regimes certified_payroll_classifications].freeze
  REGIME_KEYS = %w[federal_dbra govguam_5gca_5801 govguam_ch55 guam_h2b_ccpwr].freeze
  # Foreign key parents before their children, for the rollback lock.
  ROLLBACK_LOCK_ORDER = (%i[companies users timekeeping_sites timekeeping_work_categories] + TABLES).freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_projects
    create_regimes
    create_classifications

    execute CertifiedPayrollGuards.project_schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration,
        "Certified payroll projects, regimes and classifications must be retained. Archive them and roll back the application code."
    end

    drop_table :certified_payroll_project_regimes
    drop_table :certified_payroll_projects
    drop_table :certified_payroll_classifications
    execute CertifiedPayrollGuards.drop_project_sql
  end

  private

  def create_projects
    create_table :certified_payroll_projects do |t|
      t.bigint :company_id, null: false
      t.string :code, null: false, limit: 40
      t.string :name, null: false, limit: 160
      t.string :status, null: false, default: "active", limit: 20
      t.bigint :timekeeping_site_id
      t.string :contractor_role, null: false, limit: 20
      t.string :contract_number, limit: 80
      t.string :subcontract_number, limit: 80
      t.string :prime_contractor_name, limit: 160
      t.string :contracting_agency_name, limit: 160
      t.string :project_location, limit: 240
      t.boolean :cwhssa_applicable, null: false, default: true
      # Per-line overtime settings (SPEC 4.1). Defaults are the conservative
      # choices pending SR-02 and SR-08.
      t.string :weighted_ot_floor_mode, null: false, default: "per_classification_wd_floor", limit: 40
      t.string :excess_cash_fringe_ot_treatment, null: false, default: "include_full_cash_rate", limit: 40
      t.boolean :ccpwr_offsets_fringe, null: false, default: false
      t.string :submission_channel, null: false, default: "wh347_pdf", limit: 40
      t.boolean :requires_no_work_reports, null: false, default: false
      t.date :starts_on
      t.date :subcontract_completed_on
      t.date :prime_contract_completed_on
      t.integer :next_payroll_sequence_number, null: false, default: 1
      t.datetime :archived_at
      t.bigint :archived_by_user_id
      t.bigint :created_by_user_id, null: false
      t.timestamps null: false

      t.index "company_id, lower(btrim(code))", unique: true, name: "idx_certified_payroll_projects_code"
      t.index %i[id company_id], unique: true, name: "idx_certified_payroll_projects_tenant_key"
      # One active project per job site, so a clocked site maps to exactly one project.
      t.index %i[company_id timekeeping_site_id], unique: true,
        where: "timekeeping_site_id IS NOT NULL AND status = 'active'", name: "idx_certified_payroll_projects_active_site"
      t.index %i[company_id status], name: "idx_certified_payroll_projects_company_status"
      t.index :timekeeping_site_id, where: "timekeeping_site_id IS NOT NULL", name: "idx_certified_payroll_projects_site"
      t.index :created_by_user_id, name: "idx_certified_payroll_projects_created_by"
      t.index :archived_by_user_id, where: "archived_by_user_id IS NOT NULL", name: "idx_certified_payroll_projects_archived_by"

      t.check_constraint "status IN ('active', 'completed', 'archived')", name: "certified_payroll_projects_status_check"
      t.check_constraint "contractor_role IN ('prime', 'subcontractor')", name: "certified_payroll_projects_contractor_role_check"
      t.check_constraint "weighted_ot_floor_mode IN ('per_classification_wd_floor', 'weekly_weighted_only')",
        name: "certified_payroll_projects_ot_floor_mode_check"
      t.check_constraint "excess_cash_fringe_ot_treatment IN ('include_full_cash_rate', 'exclude_up_to_wd_fringe')",
        name: "certified_payroll_projects_excess_cash_check"
      t.check_constraint <<~SQL.squish, name: "certified_payroll_projects_submission_channel_check"
        submission_channel IN ('wh347_pdf', 'lcptracker_csv', 'emars_csv', 'custom_csv', 'both_pdf_and_portal', 'govguam_invoice_certification')
      SQL
      t.check_constraint "next_payroll_sequence_number >= 1", name: "certified_payroll_projects_sequence_positive"
      t.check_constraint "code = btrim(code) AND char_length(code) >= 1 AND code !~ '[[:cntrl:]]'", name: "certified_payroll_projects_code_shape"
      t.check_constraint "name = btrim(name) AND char_length(name) >= 1 AND name !~ '[[:cntrl:]]'", name: "certified_payroll_projects_name_shape"
      t.check_constraint <<~SQL.squish, name: "certified_payroll_projects_completion_dates"
        (starts_on IS NULL OR subcontract_completed_on IS NULL OR subcontract_completed_on >= starts_on)
        AND (starts_on IS NULL OR prime_contract_completed_on IS NULL OR prime_contract_completed_on >= starts_on)
      SQL
      t.check_constraint <<~SQL.squish, name: "certified_payroll_projects_archival_check"
        (status = 'archived' AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL)
        OR (status <> 'archived' AND archived_at IS NULL AND archived_by_user_id IS NULL)
      SQL
    end

    add_foreign_key :certified_payroll_projects, :companies, on_delete: :restrict
    add_foreign_key :certified_payroll_projects, :timekeeping_sites,
      column: %i[timekeeping_site_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_payroll_projects_site", on_delete: :restrict
    add_foreign_key :certified_payroll_projects, :users,
      column: :created_by_user_id, name: "fk_certified_payroll_projects_created_by", on_delete: :restrict
    add_foreign_key :certified_payroll_projects, :users,
      column: :archived_by_user_id, name: "fk_certified_payroll_projects_archived_by", on_delete: :restrict
  end

  def create_regimes
    create_table :certified_payroll_project_regimes do |t|
      t.bigint :company_id, null: false
      t.bigint :project_id, null: false
      t.string :regime_key, null: false, limit: 40
      # 5 GCA 5802: ten paid holidays for govguam_5gca_5801, otherwise none
      # required. The default for the 5801 regime comes from its rule set.
      t.integer :paid_holidays_per_year_required, null: false, default: 0
      t.date :effective_on, null: false
      t.date :ends_on
      t.bigint :created_by_user_id, null: false
      t.timestamps null: false

      t.index %i[id company_id], unique: true, name: "idx_certified_payroll_project_regimes_tenant_key"
      t.index %i[company_id project_id], name: "idx_certified_payroll_project_regimes_project"
      t.index :created_by_user_id, name: "idx_certified_payroll_project_regimes_created_by"

      t.check_constraint "regime_key IN (#{REGIME_KEYS.map { |key| connection.quote(key) }.join(', ')})",
        name: "certified_payroll_project_regimes_regime_key_check"
      t.check_constraint "paid_holidays_per_year_required >= 0 AND paid_holidays_per_year_required <= 366",
        name: "certified_payroll_project_regimes_holidays_check"
      t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "certified_payroll_project_regimes_range_check"
      # A regime can't apply twice on the same date to one project.
      t.exclusion_constraint "project_id WITH =, regime_key WITH =, daterange(effective_on, ends_on, '[]') WITH &&",
        using: :gist, name: "certified_payroll_project_regimes_no_overlap"
    end

    add_foreign_key :certified_payroll_project_regimes, :companies, on_delete: :restrict
    add_foreign_key :certified_payroll_project_regimes, :certified_payroll_projects,
      column: %i[project_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_payroll_project_regimes_project", on_delete: :restrict
    add_foreign_key :certified_payroll_project_regimes, :users,
      column: :created_by_user_id, name: "fk_certified_payroll_project_regimes_created_by", on_delete: :restrict
  end

  def create_classifications
    create_table :certified_payroll_classifications do |t|
      t.bigint :company_id, null: false
      t.string :code, null: false, limit: 40
      t.string :name, null: false, limit: 160
      t.bigint :timekeeping_work_category_id
      t.string :guam_ccpwr_occupation_key, limit: 80
      t.string :status, null: false, default: "active", limit: 20
      t.datetime :archived_at
      t.bigint :archived_by_user_id
      t.bigint :created_by_user_id, null: false
      t.timestamps null: false

      t.index "company_id, lower(btrim(code))", unique: true, name: "idx_certified_payroll_classifications_code"
      t.index "company_id, lower(btrim(name))", unique: true, where: "status = 'active'",
        name: "idx_certified_payroll_classifications_active_name"
      t.index %i[id company_id], unique: true, name: "idx_certified_payroll_classifications_tenant_key"
      # One active classification per clock-in work category, so a clocked choice maps to exactly one.
      t.index %i[company_id timekeeping_work_category_id], unique: true,
        where: "timekeeping_work_category_id IS NOT NULL AND status = 'active'",
        name: "idx_certified_payroll_classifications_active_category"
      t.index %i[company_id status], name: "idx_certified_payroll_classifications_company_status"
      t.index :timekeeping_work_category_id, where: "timekeeping_work_category_id IS NOT NULL",
        name: "idx_certified_payroll_classifications_category"
      t.index :created_by_user_id, name: "idx_certified_payroll_classifications_created_by"
      t.index :archived_by_user_id, where: "archived_by_user_id IS NOT NULL", name: "idx_certified_payroll_classifications_archived_by"

      t.check_constraint "status IN ('active', 'archived')", name: "certified_payroll_classifications_status_check"
      t.check_constraint "code = btrim(code) AND char_length(code) >= 1 AND code !~ '[[:cntrl:]]'",
        name: "certified_payroll_classifications_code_shape"
      t.check_constraint "name = btrim(name) AND char_length(name) >= 1 AND name !~ '[[:cntrl:]]'",
        name: "certified_payroll_classifications_name_shape"
      t.check_constraint "guam_ccpwr_occupation_key IS NULL OR (guam_ccpwr_occupation_key = btrim(guam_ccpwr_occupation_key) AND char_length(guam_ccpwr_occupation_key) >= 1)",
        name: "certified_payroll_classifications_occupation_key_shape"
      t.check_constraint <<~SQL.squish, name: "certified_payroll_classifications_archival_check"
        (status = 'archived' AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL)
        OR (status = 'active' AND archived_at IS NULL AND archived_by_user_id IS NULL)
      SQL
    end

    add_foreign_key :certified_payroll_classifications, :companies, on_delete: :restrict
    add_foreign_key :certified_payroll_classifications, :timekeeping_work_categories,
      column: %i[timekeeping_work_category_id company_id], primary_key: %i[id company_id],
      name: "fk_certified_payroll_classifications_category", on_delete: :restrict
    add_foreign_key :certified_payroll_classifications, :users,
      column: :created_by_user_id, name: "fk_certified_payroll_classifications_created_by", on_delete: :restrict
    add_foreign_key :certified_payroll_classifications, :users,
      column: :archived_by_user_id, name: "fk_certified_payroll_classifications_archived_by", on_delete: :restrict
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
