# frozen_string_literal: true

require_relative "support/timekeeping_work_line_guards"

# Phase 4 slice p4.04 (#996): native Tax ids beside the legacy cornerstone-tax
# ids Payroll already stores.
#
# Each column is nullable (native_entry_ids defaults to []) and only ever
# added next to its legacy column, which keeps its value, type and unique
# index: work_hour_* still join on tax_client_id and tax_user_id, and work
# lines keep the Tax ids they were recorded with. TaxMigration::
# PayrollCrosswalkBackfill fills the native columns from the crosswalk; the
# p4.05 readers switch over later.
#
# A native id is positive and set only where its legacy id is set. A work
# line is append-only evidence, so TimekeepingWorkLineGuards now lets an
# UPDATE record its three native ids once, from NULL, and refuses every
# other change as before.
class AddNativeIdsToPayrollCrosswalkTables < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :work_hour_client_links, :native_tax_client_id, :bigint
    add_check_constraint :work_hour_client_links, "native_tax_client_id IS NULL OR native_tax_client_id > 0",
      name: "work_hour_client_links_native_ids_check"
    add_index :work_hour_client_links, %i[organization_id native_tax_client_id], where: "native_tax_client_id IS NOT NULL",
      name: "idx_work_hour_client_links_native_client"

    add_column :work_hour_rows, :native_tax_client_id, :bigint
    add_column :work_hour_rows, :native_category_id, :bigint
    add_column :work_hour_rows, :native_task_id, :bigint
    add_column :work_hour_rows, :native_user_id, :bigint
    add_column :work_hour_rows, :native_entry_ids, :jsonb, default: [], null: false
    add_check_constraint :work_hour_rows, native_ids_check(
      "tax_client_id" => "native_tax_client_id", "category_id" => "native_category_id", "task_id" => "native_task_id",
      "tax_user_id" => "native_user_id"
    ), name: "work_hour_rows_native_ids_check"
    add_check_constraint :work_hour_rows, "jsonb_typeof(native_entry_ids) = 'array'", name: "work_hour_rows_native_entry_ids_check"
    add_index :work_hour_rows, %i[organization_id native_tax_client_id], where: "native_tax_client_id IS NOT NULL",
      name: "idx_work_hour_rows_native_client"
    add_index :work_hour_rows, %i[organization_id native_user_id], where: "native_user_id IS NOT NULL",
      name: "idx_work_hour_rows_native_user"

    add_column :work_hour_staff_links, :native_user_id, :bigint
    add_check_constraint :work_hour_staff_links, "native_user_id IS NULL OR native_user_id > 0",
      name: "work_hour_staff_links_native_ids_check"
    add_index :work_hour_staff_links, %i[organization_id native_user_id], where: "native_user_id IS NOT NULL",
      name: "idx_work_hour_staff_links_native_user"

    add_column :timekeeping_work_lines, :native_tax_client_id, :bigint
    add_column :timekeeping_work_lines, :native_category_id, :bigint
    add_column :timekeeping_work_lines, :native_task_id, :bigint
    add_check_constraint :timekeeping_work_lines, native_ids_check(
      "client_source_id" => "native_tax_client_id", "category_source_id" => "native_category_id",
      "task_source_id" => "native_task_id"
    ), name: "tk_work_lines_native_ids_check"
    add_index :timekeeping_work_lines, %i[company_id native_tax_client_id], where: "native_tax_client_id IS NOT NULL",
      name: "idx_tk_work_lines_native_client"
    execute TimekeepingWorkLineGuards.schema_sql(include_native_ids: true)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    # The native ids are derived from the crosswalk and come back with the
    # backfill; the work lines' append-only guard returns first.
    execute TimekeepingWorkLineGuards.schema_sql
    execute "DROP FUNCTION IF EXISTS #{TimekeepingWorkLineGuards::NATIVE_ID_FUNCTION_NAME}()"
    remove_index :timekeeping_work_lines, name: "idx_tk_work_lines_native_client"
    remove_check_constraint :timekeeping_work_lines, name: "tk_work_lines_native_ids_check"
    remove_columns :timekeeping_work_lines, :native_tax_client_id, :native_category_id, :native_task_id

    remove_index :work_hour_staff_links, name: "idx_work_hour_staff_links_native_user"
    remove_check_constraint :work_hour_staff_links, name: "work_hour_staff_links_native_ids_check"
    remove_column :work_hour_staff_links, :native_user_id

    remove_index :work_hour_rows, name: "idx_work_hour_rows_native_user"
    remove_index :work_hour_rows, name: "idx_work_hour_rows_native_client"
    remove_check_constraint :work_hour_rows, name: "work_hour_rows_native_entry_ids_check"
    remove_check_constraint :work_hour_rows, name: "work_hour_rows_native_ids_check"
    remove_columns :work_hour_rows, :native_tax_client_id, :native_category_id, :native_task_id, :native_user_id, :native_entry_ids

    remove_index :work_hour_client_links, name: "idx_work_hour_client_links_native_client"
    remove_check_constraint :work_hour_client_links, name: "work_hour_client_links_native_ids_check"
    remove_column :work_hour_client_links, :native_tax_client_id
  end

  private

  # Each native id is positive and set only where its legacy id is set.
  def native_ids_check(columns)
    columns.map do |legacy, native|
      "(#{native} IS NULL OR (#{native} > 0 AND #{legacy} IS NOT NULL))"
    end.join(" AND ")
  end
end
