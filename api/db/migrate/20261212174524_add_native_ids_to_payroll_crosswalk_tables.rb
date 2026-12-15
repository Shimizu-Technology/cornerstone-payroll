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
# UPDATE in the Payroll system scope record its three native ids once, from
# NULL, and refuses every other change as before.
#
# These tables already hold rows, so the checks are added NOT VALID and
# validated separately (SHARE UPDATE EXCLUSIVE, so writers keep working).
# That needs each step in its own transaction, so every step can be repeated
# after an interruption.
class AddNativeIdsToPayrollCrosswalkTables < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  LOCK_TIMEOUT = "5s"
  # table => { legacy column => native column }, the native ids each table
  # gains and the legacy id each one needs.
  NATIVE_IDS = {
    "work_hour_client_links" => { "tax_client_id" => "native_tax_client_id" },
    "work_hour_rows" => {
      "tax_client_id" => "native_tax_client_id", "category_id" => "native_category_id", "task_id" => "native_task_id",
      "tax_user_id" => "native_user_id"
    },
    "work_hour_staff_links" => { "tax_user_id" => "native_user_id" },
    "timekeeping_work_lines" => {
      "client_source_id" => "native_tax_client_id", "category_source_id" => "native_category_id",
      "task_source_id" => "native_task_id"
    }
  }.freeze
  CHECKS = {
    "work_hour_client_links" => "work_hour_client_links_native_ids_check", "work_hour_rows" => "work_hour_rows_native_ids_check",
    "work_hour_staff_links" => "work_hour_staff_links_native_ids_check", "timekeeping_work_lines" => "tk_work_lines_native_ids_check"
  }.freeze
  ENTRY_IDS_CHECK = "work_hour_rows_native_entry_ids_check"
  # [table, columns, name], each partial on its last column being set.
  INDEXES = [
    [ "work_hour_client_links", %w[organization_id native_tax_client_id], "idx_work_hour_client_links_native_client" ],
    [ "work_hour_rows", %w[organization_id native_tax_client_id], "idx_work_hour_rows_native_client" ],
    [ "work_hour_rows", %w[organization_id native_user_id], "idx_work_hour_rows_native_user" ],
    [ "work_hour_staff_links", %w[organization_id native_user_id], "idx_work_hour_staff_links_native_user" ],
    [ "timekeeping_work_lines", %w[company_id native_tax_client_id], "idx_tk_work_lines_native_client" ]
  ].freeze

  def up
    with_session_lock_timeout do
      NATIVE_IDS.each do |table, columns|
        columns.each_value { |native| add_column table, native, :bigint, if_not_exists: true }
      end
      add_column :work_hour_rows, :native_entry_ids, :jsonb, default: [], null: false, if_not_exists: true

      NATIVE_IDS.each { |table, columns| add_validated_check_constraint(table, CHECKS.fetch(table), native_ids_check(columns)) }
      add_validated_check_constraint("work_hour_rows", ENTRY_IDS_CHECK, "jsonb_typeof(native_entry_ids) = 'array'")
      INDEXES.each do |table, columns, name|
        add_index table, columns, where: "#{columns.last} IS NOT NULL", name: name, if_not_exists: true
      end
      execute TimekeepingWorkLineGuards.schema_sql(include_native_ids: true)
    end
  end

  def down
    with_session_lock_timeout do
      # The native ids are derived from the crosswalk and come back with the
      # backfill; the work lines' append-only guard returns first.
      execute TimekeepingWorkLineGuards.schema_sql
      execute "DROP FUNCTION IF EXISTS #{TimekeepingWorkLineGuards::NATIVE_ID_FUNCTION_NAME}()"
      INDEXES.reverse_each { |table, _columns, name| remove_index table, name: name, if_exists: true }
      remove_check_constraint :work_hour_rows, name: ENTRY_IDS_CHECK, if_exists: true
      NATIVE_IDS.each_key { |table| remove_check_constraint table, name: CHECKS.fetch(table), if_exists: true }
      remove_column :work_hour_rows, :native_entry_ids, if_exists: true
      NATIVE_IDS.each do |table, columns|
        columns.each_value { |native| remove_column table, native, if_exists: true }
      end
    end
  end

  private

  # Each native id is positive and set only where its legacy id is set.
  def native_ids_check(columns)
    columns.map do |legacy, native|
      "(#{native} IS NULL OR (#{native} > 0 AND #{legacy} IS NOT NULL))"
    end.join(" AND ")
  end

  # Without a DDL transaction SET LOCAL would have no effect.
  def with_session_lock_timeout
    previous = select_value("SHOW lock_timeout")
    execute "SET lock_timeout = #{connection.quote(LOCK_TIMEOUT)}"
    yield
  ensure
    execute "SET lock_timeout = #{connection.quote(previous || '0')}"
  end

  # Adds the check NOT VALID, then validates it, skipping whichever step a
  # rerun after a partial failure already did. The lookup is by name only:
  # check_constraint_exists?(validate: false) misses a validated constraint.
  def add_validated_check_constraint(table, name, expression)
    add_check_constraint table, expression, name: name, validate: false unless check_constraint_exists?(table, name: name)
    validate_check_constraint table, name: name unless check_constraint_validated?(table, name)
  end

  def check_constraint_validated?(table, name)
    select_value(<<~SQL) == true
      SELECT convalidated FROM pg_constraint
      WHERE conrelid = #{connection.quote(table)}::regclass AND conname = #{connection.quote(name)}
    SQL
  end
end
