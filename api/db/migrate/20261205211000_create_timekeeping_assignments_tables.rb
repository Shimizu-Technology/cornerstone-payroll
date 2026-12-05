# frozen_string_literal: true

require_relative "support/timekeeping_assignment_guards"

class CreateTimekeepingAssignmentsTables < ActiveRecord::Migration[8.1]
  TABLES = %w[
    timekeeping_sites
    timekeeping_review_groups
    timekeeping_work_categories
    timekeeping_schedules
    timekeeping_worker_assignments
    timekeeping_worker_assignment_sites
    timekeeping_worker_assignment_categories
    timekeeping_work_choice_records
  ].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_sites
    create_review_groups
    create_work_categories
    create_schedules
    create_worker_assignments
    create_worker_assignment_sites
    create_worker_assignment_categories
    create_work_choice_records
    execute TimekeepingAssignmentGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    # The migration maintenance owner needs BYPASSRLS to check all tenants under FORCE RLS.
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration, "Timekeeping assignment and work choice history must be retained. Switch off Phone clock and roll back the application code."
    end

    drop_table :timekeeping_work_choice_records
    drop_table :timekeeping_worker_assignment_categories
    drop_table :timekeeping_worker_assignment_sites
    drop_table :timekeeping_worker_assignments
    drop_table :timekeeping_schedules
    drop_table :timekeeping_work_categories
    drop_table :timekeeping_review_groups
    drop_table :timekeeping_sites
    execute "DROP FUNCTION IF EXISTS guard_timekeeping_work_choice_punch_facts()"
    execute "DROP FUNCTION IF EXISTS guard_timekeeping_assignment_child_insert()"
    execute "DROP FUNCTION IF EXISTS prevent_timekeeping_assignment_evidence_mutation()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_assignment_lifecycle()"
    execute "DROP FUNCTION IF EXISTS protect_timekeeping_catalog_retention()"
  end

  private

  def create_sites
    create_table :timekeeping_sites do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :name, null: false
      t.string :code
      t.string :timezone, null: false, default: "Pacific/Guam"
      t.string :status, null: false, default: "active"
      t.datetime :archived_at
      t.references :archived_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :created_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_timekeeping_sites_tenant_key
      t.index %i[company_id status], name: :idx_timekeeping_sites_company_status
      t.index "company_id, lower(btrim(name))",
        unique: true,
        where: "status = 'active'",
        name: :idx_timekeeping_sites_active_name
      t.index "company_id, lower(btrim(code))",
        unique: true,
        where: "code IS NOT NULL AND status = 'active'",
        name: :idx_timekeeping_sites_active_code

      t.check_constraint "char_length(btrim(name)) BETWEEN 1 AND 120", name: :timekeeping_sites_name_check
      t.check_constraint "code IS NULL OR char_length(btrim(code)) BETWEEN 1 AND 40", name: :timekeeping_sites_code_check
      t.check_constraint "char_length(btrim(timezone)) BETWEEN 1 AND 64", name: :timekeeping_sites_timezone_check
      t.check_constraint "status IN ('active', 'archived')", name: :timekeeping_sites_status_check
      t.check_constraint <<~SQL.squish, name: :timekeeping_sites_archival_check
        (status = 'active' AND archived_at IS NULL AND archived_by_user_id IS NULL)
        OR (status = 'archived' AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL)
      SQL
    end
  end

  def create_review_groups
    create_table :timekeeping_review_groups do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :name, null: false
      t.string :code
      t.string :status, null: false, default: "active"
      t.datetime :archived_at
      t.references :archived_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :created_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_timekeeping_review_groups_tenant_key
      t.index %i[company_id status], name: :idx_timekeeping_review_groups_company_status
      t.index "company_id, lower(btrim(name))",
        unique: true,
        where: "status = 'active'",
        name: :idx_timekeeping_review_groups_active_name
      t.index "company_id, lower(btrim(code))",
        unique: true,
        where: "code IS NOT NULL AND status = 'active'",
        name: :idx_timekeeping_review_groups_active_code

      t.check_constraint "char_length(btrim(name)) BETWEEN 1 AND 120", name: :timekeeping_review_groups_name_check
      t.check_constraint "code IS NULL OR char_length(btrim(code)) BETWEEN 1 AND 40", name: :timekeeping_review_groups_code_check
      t.check_constraint "status IN ('active', 'archived')", name: :timekeeping_review_groups_status_check
      t.check_constraint <<~SQL.squish, name: :timekeeping_review_groups_archival_check
        (status = 'active' AND archived_at IS NULL AND archived_by_user_id IS NULL)
        OR (status = 'archived' AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL)
      SQL
    end
  end

  def create_work_categories
    create_table :timekeeping_work_categories do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :name, null: false
      t.string :code
      t.string :status, null: false, default: "active"
      t.datetime :archived_at
      t.references :archived_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :created_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_timekeeping_work_categories_tenant_key
      t.index %i[company_id status], name: :idx_timekeeping_work_categories_company_status
      t.index "company_id, lower(btrim(name))",
        unique: true,
        where: "status = 'active'",
        name: :idx_timekeeping_work_categories_active_name
      t.index "company_id, lower(btrim(code))",
        unique: true,
        where: "code IS NOT NULL AND status = 'active'",
        name: :idx_timekeeping_work_categories_active_code

      t.check_constraint "char_length(btrim(name)) BETWEEN 1 AND 120", name: :timekeeping_work_categories_name_check
      t.check_constraint "code IS NULL OR char_length(btrim(code)) BETWEEN 1 AND 40", name: :timekeeping_work_categories_code_check
      t.check_constraint "status IN ('active', 'archived')", name: :timekeeping_work_categories_status_check
      t.check_constraint <<~SQL.squish, name: :timekeeping_work_categories_archival_check
        (status = 'active' AND archived_at IS NULL AND archived_by_user_id IS NULL)
        OR (status = 'archived' AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL)
      SQL
    end
  end

  def create_schedules
    create_table :timekeeping_schedules do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :name, null: false
      t.string :timezone, null: false, default: "Pacific/Guam"
      t.jsonb :workdays, null: false, default: []
      t.integer :start_time_minutes, null: false
      t.integer :end_time_minutes, null: false
      t.boolean :crosses_midnight, null: false, default: false
      t.integer :early_clock_in_minutes, null: false, default: 5
      t.string :status, null: false, default: "active"
      t.datetime :archived_at
      t.references :archived_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.references :created_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_timekeeping_schedules_tenant_key
      t.index %i[company_id status], name: :idx_timekeeping_schedules_company_status
      t.index "company_id, lower(btrim(name))",
        unique: true,
        where: "status = 'active'",
        name: :idx_timekeeping_schedules_active_name

      t.check_constraint "char_length(btrim(name)) BETWEEN 1 AND 120", name: :timekeeping_schedules_name_check
      t.check_constraint "char_length(btrim(timezone)) BETWEEN 1 AND 64", name: :timekeeping_schedules_timezone_check
      t.check_constraint "jsonb_typeof(workdays) = 'array'", name: :timekeeping_schedules_workdays_check
      t.check_constraint "start_time_minutes BETWEEN 0 AND 1439", name: :timekeeping_schedules_start_minutes_check
      t.check_constraint "end_time_minutes BETWEEN 0 AND 1439", name: :timekeeping_schedules_end_minutes_check
      t.check_constraint <<~SQL.squish, name: :timekeeping_schedules_window_check
        (crosses_midnight = FALSE AND end_time_minutes > start_time_minutes)
        OR (crosses_midnight = TRUE AND end_time_minutes <> start_time_minutes)
      SQL
      t.check_constraint "early_clock_in_minutes BETWEEN 0 AND 120", name: :timekeeping_schedules_early_window_check
      t.check_constraint "status IN ('active', 'archived')", name: :timekeeping_schedules_status_check
      t.check_constraint <<~SQL.squish, name: :timekeeping_schedules_archival_check
        (status = 'active' AND archived_at IS NULL AND archived_by_user_id IS NULL)
        OR (status = 'archived' AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL)
      SQL
    end
  end

  def create_worker_assignments
    create_table :timekeeping_worker_assignments do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id, null: false
      t.bigint :schedule_id
      t.bigint :review_group_id
      t.string :status, null: false, default: "active"
      t.integer :version, null: false, default: 1
      t.references :assigned_by_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :assigned_at, null: false
      t.datetime :superseded_at
      t.references :superseded_by_user, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_timekeeping_worker_assignments_tenant_key
      t.index %i[id company_id clock_subject_id], unique: true, name: :idx_timekeeping_worker_assignments_subject_key
      t.index %i[id company_id clock_subject_id version], unique: true, name: :idx_tk_worker_assignments_subject_version_key
      t.index %i[company_id clock_subject_id],
        unique: true,
        where: "status = 'active'",
        name: :idx_timekeeping_worker_assignments_one_active
      t.index %i[company_id clock_subject_id version],
        unique: true,
        name: :idx_timekeeping_worker_assignments_version
      t.index %i[company_id employee_id status], name: :idx_timekeeping_worker_assignments_employee_status

      t.check_constraint "status IN ('active', 'superseded')", name: :timekeeping_worker_assignments_status_check
      t.check_constraint "version >= 1", name: :timekeeping_worker_assignments_version_check
      t.check_constraint <<~SQL.squish, name: :timekeeping_worker_assignments_lifecycle_check
        (status = 'active' AND superseded_at IS NULL AND superseded_by_user_id IS NULL)
        OR (status = 'superseded' AND superseded_at IS NOT NULL AND superseded_by_user_id IS NOT NULL)
      SQL
    end

    add_foreign_key :timekeeping_worker_assignments, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_timekeeping_worker_assignments_subject, on_delete: :restrict
    add_foreign_key :timekeeping_worker_assignments, :timekeeping_schedules,
      column: %i[schedule_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_worker_assignments_schedule, on_delete: :restrict
    add_foreign_key :timekeeping_worker_assignments, :timekeeping_review_groups,
      column: %i[review_group_id company_id], primary_key: %i[id company_id],
      name: :fk_timekeeping_worker_assignments_review_group, on_delete: :restrict
  end

  def create_worker_assignment_sites
    create_table :timekeeping_worker_assignment_sites do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :worker_assignment_id, null: false
      t.bigint :site_id, null: false
      t.boolean :is_primary, null: false, default: false
      t.datetime :created_at, null: false

      t.index %i[worker_assignment_id site_id], unique: true, name: :idx_tk_assignment_sites_unique
      t.index :worker_assignment_id,
        unique: true,
        where: "is_primary = TRUE",
        name: :idx_tk_assignment_sites_one_primary
      t.index %i[company_id site_id], name: :idx_tk_assignment_sites_company_site
    end

    add_foreign_key :timekeeping_worker_assignment_sites, :timekeeping_worker_assignments,
      column: %i[worker_assignment_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_assignment_sites_assignment, on_delete: :restrict
    add_foreign_key :timekeeping_worker_assignment_sites, :timekeeping_sites,
      column: %i[site_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_assignment_sites_site, on_delete: :restrict
  end

  def create_worker_assignment_categories
    create_table :timekeeping_worker_assignment_categories do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :worker_assignment_id, null: false
      t.bigint :work_category_id, null: false
      t.datetime :created_at, null: false

      t.index %i[worker_assignment_id work_category_id], unique: true, name: :idx_tk_assignment_categories_unique
      t.index %i[company_id work_category_id], name: :idx_tk_assignment_categories_company_category
    end

    add_foreign_key :timekeeping_worker_assignment_categories, :timekeeping_worker_assignments,
      column: %i[worker_assignment_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_assignment_categories_assignment, on_delete: :restrict
    add_foreign_key :timekeeping_worker_assignment_categories, :timekeeping_work_categories,
      column: %i[work_category_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_assignment_categories_category, on_delete: :restrict
  end

  def create_work_choice_records
    create_table :timekeeping_work_choice_records do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :clock_subject_id, null: false
      t.bigint :employee_id, null: false
      t.bigint :shift_id, null: false
      t.bigint :punch_id, null: false
      t.string :punch_type, null: false, default: "clock_in"
      t.string :capture_channel, null: false, default: "phone"
      t.string :client_action_key, null: false
      t.bigint :worker_assignment_id, null: false
      t.integer :assignment_version, null: false
      t.bigint :module_switch_id, null: false
      t.bigint :site_id, null: false
      t.bigint :work_category_id, null: false
      t.bigint :schedule_id
      t.bigint :review_group_id
      t.references :actor_user, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.bigint :employee_account_link_id, null: false
      t.string :site_name_snapshot, null: false
      t.string :work_category_name_snapshot, null: false
      t.string :schedule_name_snapshot
      t.string :review_group_name_snapshot
      t.string :note
      t.datetime :recorded_at, null: false
      t.date :work_date, null: false
      t.string :timezone, null: false, default: "Pacific/Guam"
      t.datetime :created_at, null: false

      t.index :shift_id, unique: true, name: :idx_tk_work_choice_records_unique_shift
      t.index :punch_id, unique: true, name: :idx_tk_work_choice_records_unique_punch
      t.index %i[company_id clock_subject_id recorded_at id],
        order: { recorded_at: :desc, id: :desc },
        name: :idx_tk_work_choice_records_subject_history
      t.index %i[company_id employee_id recorded_at id],
        order: { recorded_at: :desc, id: :desc },
        name: :idx_tk_work_choice_records_employee_history
      t.index %i[company_id work_date], name: :idx_tk_work_choice_records_company_date
      t.index %i[company_id worker_assignment_id], name: :idx_tk_work_choice_records_assignment

      t.check_constraint "punch_type = 'clock_in'", name: :tk_work_choice_records_punch_type_check
      t.check_constraint "capture_channel = 'phone'", name: :tk_work_choice_records_channel_check
      t.check_constraint "char_length(btrim(client_action_key)) BETWEEN 1 AND 128", name: :tk_work_choice_records_action_key_check
      t.check_constraint "assignment_version >= 1", name: :tk_work_choice_records_assignment_version_check
      t.check_constraint "char_length(btrim(site_name_snapshot)) BETWEEN 1 AND 120", name: :tk_work_choice_records_site_name_check
      t.check_constraint "char_length(btrim(work_category_name_snapshot)) BETWEEN 1 AND 120", name: :tk_work_choice_records_category_name_check
      t.check_constraint "schedule_name_snapshot IS NULL OR char_length(btrim(schedule_name_snapshot)) BETWEEN 1 AND 120", name: :tk_work_choice_records_schedule_name_check
      t.check_constraint "review_group_name_snapshot IS NULL OR char_length(btrim(review_group_name_snapshot)) BETWEEN 1 AND 120", name: :tk_work_choice_records_review_group_name_check
      t.check_constraint "note IS NULL OR char_length(btrim(note)) <= 240", name: :tk_work_choice_records_note_check
      t.check_constraint "char_length(btrim(timezone)) BETWEEN 1 AND 64", name: :tk_work_choice_records_timezone_check
    end

    add_foreign_key :timekeeping_work_choice_records, :timekeeping_clock_subjects,
      column: %i[clock_subject_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_tk_work_choice_records_subject, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_shifts,
      column: %i[shift_id company_id clock_subject_id], primary_key: %i[id company_id clock_subject_id],
      name: :fk_tk_work_choice_records_shift, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_punches,
      column: %i[punch_id company_id clock_subject_id shift_id punch_type capture_channel client_action_key actor_user_id],
      primary_key: %i[id company_id clock_subject_id shift_id punch_type capture_channel client_action_key actor_user_id],
      name: :fk_tk_work_choice_records_punch_action, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_punches,
      column: %i[punch_id company_id employee_account_link_id],
      primary_key: %i[id company_id employee_account_link_id],
      name: :fk_tk_work_choice_records_punch_link, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_worker_assignments,
      column: %i[worker_assignment_id company_id clock_subject_id assignment_version],
      primary_key: %i[id company_id clock_subject_id version],
      name: :fk_tk_work_choice_records_assignment, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :company_module_switches,
      column: %i[module_switch_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_work_choice_records_module_switch, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_sites,
      column: %i[site_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_work_choice_records_site, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_work_categories,
      column: %i[work_category_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_work_choice_records_category, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_worker_assignment_sites,
      column: %i[worker_assignment_id site_id], primary_key: %i[worker_assignment_id site_id],
      name: :fk_tk_work_choice_records_assigned_site, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_worker_assignment_categories,
      column: %i[worker_assignment_id work_category_id], primary_key: %i[worker_assignment_id work_category_id],
      name: :fk_tk_work_choice_records_assigned_category, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_schedules,
      column: %i[schedule_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_work_choice_records_schedule, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :timekeeping_review_groups,
      column: %i[review_group_id company_id], primary_key: %i[id company_id],
      name: :fk_tk_work_choice_records_review_group, on_delete: :restrict
    add_foreign_key :timekeeping_work_choice_records, :employee_account_links,
      column: %i[employee_account_link_id employee_id company_id actor_user_id],
      primary_key: %i[id employee_id company_id user_id],
      name: :fk_tk_work_choice_records_employee_account_link, on_delete: :restrict
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    TABLES.each do |table_name|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table_name}', NULL, NULL, false)"
      next unless rls_enforced

      execute "ALTER TABLE #{table_name} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table_name} FORCE ROW LEVEL SECURITY"
    end
  end
end
