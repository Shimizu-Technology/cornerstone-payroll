# frozen_string_literal: true

require_relative "support/legacy_tax_redirect_guards"

# Phase 4 slice p4.06 (#998): the read-only legacy_tax_redirect_lookup
# SECURITY DEFINER function behind GET /api/v1/public/legacy_tax_redirect.
# It adds no table and changes no policy.
class InstallLegacyTaxRedirectLookup < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute LegacyTaxRedirectGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute LegacyTaxRedirectGuards.drop_sql(current_schema)
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end
end
