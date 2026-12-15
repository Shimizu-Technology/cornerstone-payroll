# frozen_string_literal: true

require_relative "support/native_time_pay_guards"

# Phase 3/4 GA (#1321): drop the Phase 2 demo-only insert trigger on
# native_time_pay_authorizations and replace it with an active operating
# company guard so opted-in real companies can authorize Payroll time pay while
# practice copies (migration_rehearsal non-demo / sourced copies) and inactive
# companies remain blocked at the database layer. All retention, immutability,
# and native allocation integrity triggers remain intact.
#
# Zero new tables, so the RLS table count stays unchanged (EXPECT_RLS = 312).
class AllowRealCompanyNativeTimePayAuthorizations < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      schema = connection.select_value("SELECT current_schema()")
      execute NativeTimePayGuards.authorization_insert_guard_sql(allow_real_companies: true, schema: schema)
    end
  end

  def down
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      execute "LOCK TABLE native_time_pay_authorizations IN SHARE ROW EXCLUSIVE MODE"

      has_non_demo = connection.select_value(<<~SQL.squish)
        SELECT EXISTS (
          SELECT 1
          FROM native_time_pay_authorizations authorizations
          JOIN companies ON companies.id = authorizations.company_id
          WHERE NOT (
            companies.demo IS TRUE
            OR (
              companies.payroll_environment = 'migration_rehearsal'
              AND companies.test_workspace_purpose IS NOT DISTINCT FROM 'demo'
            )
          )
        )
      SQL
      if has_non_demo
        raise ActiveRecord::IrreversibleMigration,
          "Cannot restore native_time_pay_authorizations_demo_only while non-demo Payroll time pay authorizations exist."
      end

      schema = connection.select_value("SELECT current_schema()")
      execute NativeTimePayGuards.authorization_insert_guard_sql(allow_real_companies: false, schema: schema)
    end
  end
end
