# frozen_string_literal: true

require_relative "support/isolated_tax_rls_runtime_functions"

# Phase 2 build-ahead (#968): installs the non-raising GUC readers and the
# organization_module_runtime_state SECURITY DEFINER resolver that Tax
# Practice and Website policies and scopes use. Function DDL and ACL grants
# only; no Payroll table or policy changes.
class CreateIsolatedTaxRlsRuntimeFunctions < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute IsolatedTaxRlsRuntimeFunctions.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute IsolatedTaxRlsRuntimeFunctions.drop_sql(current_schema)
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end
end
