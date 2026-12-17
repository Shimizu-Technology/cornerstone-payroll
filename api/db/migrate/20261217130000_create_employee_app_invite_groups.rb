# frozen_string_literal: true

# Progress of a company's group of employee app email invites, kept until now
# in audit_logs rows (#1254). Additive only: two new, empty company-scoped
# tables under the standard company RLS policy (EXPECT_RLS 314 -> 316).
#
# No backfill: the app still writes the same audit rows as history, and
# EmployeeAppInviteBatch::AuditImport copies in a group the previous release
# started. For the same reason rolling back loses nothing: the previous
# release reads the audit rows.
class CreateEmployeeAppInviteGroups < ActiveRecord::Migration[8.1]
  GROUPS = :employee_app_invite_groups
  RESULTS = :employee_app_invite_group_results

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table GROUPS do |t|
      t.bigint :company_id, null: false
      # The employee_app_invites#queued audit row. It's the ID pages and jobs use.
      t.bigint :queued_audit_log_id, null: false
      t.string :operation, null: false
      t.string :request_key, null: false
      t.bigint :employee_ids, array: true, null: false
      t.bigint :started_by_user_id
      t.string :started_by_name
      t.boolean :started_by_staff, null: false, default: false
      t.string :ip_address
      t.string :user_agent
      t.string :request_id
      t.datetime :started_at, null: false
      t.datetime :finished_at
      t.datetime :superseded_at
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_ea_invite_groups_tenant_key
      t.index :queued_audit_log_id, unique: true, name: :idx_ea_invite_groups_queued_audit_log
      t.index %i[company_id request_key], unique: true, name: :idx_ea_invite_groups_request_key
      t.index %i[company_id started_at], name: :idx_ea_invite_groups_company_started
      # One group per company at a time.
      t.index :company_id, unique: true, where: "finished_at IS NULL AND superseded_at IS NULL", name: :idx_ea_invite_groups_one_open
      t.index :started_by_user_id, name: :idx_ea_invite_groups_started_by

      t.check_constraint "operation IN ('invite', 'resend')", name: :ea_invite_groups_operation_check
      t.check_constraint "cardinality(employee_ids) > 0", name: :ea_invite_groups_employee_ids_check
      t.check_constraint "btrim(request_key) <> ''", name: :ea_invite_groups_request_key_check
    end

    create_table RESULTS do |t|
      t.bigint :company_id, null: false
      t.bigint :employee_app_invite_group_id, null: false
      # As requested, so it may not be this company's employee ("Employee not found").
      t.bigint :employee_id, null: false
      t.string :employee_name, null: false
      t.string :outcome, null: false
      t.text :message
      t.boolean :staff_only, null: false, default: false
      t.datetime :created_at, null: false

      # One result per person, so nobody is worked through twice.
      t.index %i[employee_app_invite_group_id employee_id], unique: true, name: :idx_ea_invite_group_results_person
      t.index %i[employee_app_invite_group_id company_id], name: :idx_ea_invite_group_results_group
      t.index :company_id, name: :idx_ea_invite_group_results_company
      t.check_constraint "btrim(outcome) <> ''", name: :ea_invite_group_results_outcome_check
    end

    add_foreign_key GROUPS, :companies, on_delete: :restrict
    add_foreign_key GROUPS, :users, column: :started_by_user_id, on_delete: :nullify
    add_foreign_key RESULTS, :companies, on_delete: :restrict
    add_foreign_key RESULTS, GROUPS, column: %i[employee_app_invite_group_id company_id], primary_key: %i[id company_id],
      name: :fk_ea_invite_group_results_group, on_delete: :restrict

    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    drop_table RESULTS
    drop_table GROUPS
  end

  private

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    [ GROUPS, RESULTS ].each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
