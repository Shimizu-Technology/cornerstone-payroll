# frozen_string_literal: true

require "digest"

# A short digest of every row the company's year-to-date payroll totals read.
# It is the cache key for those totals, so a stored answer is only found while
# none of those rows has changed: an edit, a new or removed row, or a restore
# gives a new key, and nothing has to remember to clear the old entry.
#
# Each table contributes its row count, the sum of its ids, and the sum and the
# highest of its rows' xmin. xmin is the transaction that last wrote the row, so
# the digest moves for any write however it was made (save, update_columns,
# update_all, raw SQL), which updated_at alone does not promise. A new write
# always carries the newest xmin, so the maximum moves even if a vacuum that
# froze old rows happened to lower the sum by the same amount.
#
# Keep TABLES in step with what ReportsController#ytd_company_totals reads. The
# spec for this class fails when that computation touches a table not listed.
class PayrollTotalsFingerprint
  TABLES = %w[
    deduction_types
    employees
    historical_employee_ytd_balances
    historical_import_batches
    historical_pay_periods
    historical_paycheck_adjustments
    historical_paychecks
    historical_ytd_bridges
    pay_periods
    payroll_field_definitions
    payroll_item_deductions
    payroll_item_earnings
    payroll_item_field_entries
    payroll_item_legacy_dispositions
    payroll_items
    payroll_liability_entries
    payroll_liability_postings
  ].freeze

  def self.for_company(company_id)
    new(company_id).digest
  end

  def initialize(company_id)
    @company_id = Integer(company_id)
  end

  # One statement, read before the totals are, so a row written in between
  # leaves the cached answer under the older key and the next read recomputes.
  # Sorted because UNION ALL does not promise an order.
  def digest
    rows = ActiveRecord::Base.connection.select_rows(sql)
    Digest::SHA256.hexdigest(rows.sort.flatten.join("|"))
  end

  private

  def sql
    selects = [ summary("companies", "id = #{@company_id}") ] + TABLES.map { |table| summary(table, "company_id = #{@company_id}") }
    selects.join("\nUNION ALL\n")
  end

  def summary(table, condition)
    "SELECT '#{table}', count(*), coalesce(sum(id), 0), coalesce(sum(xmin::text::bigint), 0), coalesce(max(xmin::text::bigint), 0) FROM #{table} WHERE #{condition}"
  end
end
